// TransferJournal.swift - The durable record of queued and finished transfers.
import Foundation
import Darwin
import Synchronization
import CryptoKit

/// Only the explicit repair pass can replace an unreadable result list.
/// Ordinary journal, report and import decoders remain strict.
private final class JournalResultRepair: Sendable {
    static let key = CodingUserInfoKey(rawValue: "BitMatch.JournalResultRepair")!
    let ids = Mutex<Set<UUID>>([])
}

public struct JournalRepairPlan: Sendable, Equatable {
    public let affectedCount: Int
    public let recordCount: Int
    fileprivate let digest: Data
}

public enum LocalTransferState: String, Codable, Sendable {
    case queued, running, interrupted, completed, issues, failed, cancelled

    public var canRetry: Bool { self == .queued || self == .interrupted || self == .issues || self == .failed || self == .cancelled }

    /// The Queue tab is active work only; every terminal attempt belongs in History.
    public var showsInQueue: Bool { self == .queued || self == .running }
}

/// The original selection, including its identity. Never substitute a new disk at the same path.
public struct LocalTransferResource: Codable, Sendable {
    public let url: URL
    public let bookmark: Data
    public let volumeID: String?
    public let resourceID: String?
    public let creationDate: Date?
    /// Device-free file identifier (the inode or synthesized file ID without
    /// the mount's device number), which survives a remount where
    /// `resourceID` does not. Recorded only on macOS for local, non-cloud
    /// folders with a birth time; nil otherwise and in older records.
    public let fileID: UInt64?
    /// The card's name where the folder name is only an identifier (a card
    /// chosen at its root on iOS); nil when the folder name is the name. The
    /// record is where this name lives: `VolumeRoute` only caches it.
    public let displayName: String?

    public init(url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var current = url
        current.removeAllCachedResourceValues()
        let values = try current.resourceValues(forKeys: Self.identityKeys)
        guard values.isDirectory == true else { throw LocalTransferJournalError.unavailable(url.lastPathComponent) }
        self.url = url
        let name = VolumeRoute.cardName(for: url)
        displayName = name == url.lastPathComponent ? nil : name
        volumeID = Self.volumeIdentity(values)
        resourceID = values.fileResourceIdentifier.map { String(describing: $0) }
        creationDate = values.creationDate
        #if os(macOS)
        fileID = Self.fileIDIfTrusted(fileIdentifier: values.fileIdentifier, volumeIsLocal: values.volumeIsLocal,
                                      isUbiquitous: values.isUbiquitousItem, creationDate: values.creationDate,
                                      path: url.resolvingSymlinksInPath().path)
        bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        fileID = nil
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    /// A file identifier is trusted as durable folder identity only on a
    /// local, non-cloud volume (network shares and File Provider domains may
    /// synthesize it), only when the folder has a birth time to discriminate
    /// a recreated folder with a reused identifier, and only when non-zero.
    static func fileIDIfTrusted(fileIdentifier: UInt64?, volumeIsLocal: Bool?, isUbiquitous: Bool?,
                                creationDate: Date?, path: String) -> UInt64? {
        // `isUbiquitousItem` reads nil on every ordinary local folder (external
        // drives included) and true only inside iCloud Drive, so nil is local.
        guard let fileIdentifier, fileIdentifier != 0, volumeIsLocal == true, isUbiquitous != true,
              creationDate != nil, !BackupTargetPolicy.isCloudManagedPath(path) else { return nil }
        return fileIdentifier
    }

    /// Read access for optional history previews; requires the original destination identity.
    public func beginReadAccess() throws -> LocalTransferReadAccess {
        let resolved = try resolve()
        let scoped = resolved.startAccessingSecurityScopedResource()
        do {
            try validateIdentity(at: resolved)
            return LocalTransferReadAccess(url: resolved, scoped: scoped)
        } catch {
            if scoped { resolved.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    /// Report settlement may use the recorded path when no volume identity was recorded.
    fileprivate func beginReportAccess(at root: URL) throws -> LocalTransferReadAccess {
        if volumeID != nil { return try beginReadAccess() }
        let resolved = try? resolve()
        let accessURL = resolved.flatMap { url in
            PathContainment.isSamePath(url.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path) ? url : nil
        } ?? root
        let scoped = accessURL.startAccessingSecurityScopedResource()
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            if scoped { accessURL.stopAccessingSecurityScopedResource() }
            throw LocalTransferJournalError.unavailable(root.lastPathComponent)
        }
        return LocalTransferReadAccess(url: accessURL, scoped: scoped)
    }

    fileprivate func resolve() throws -> URL {
        var stale = false
        #if os(macOS)
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        #endif
        guard !stale else { throw LocalTransferJournalError.unavailable(url.lastPathComponent) }
        // Every run of a record resolves its source first, so this is where
        // the record's own name takes precedence for the path about to be
        // used: the backup folder is then the one its first attempt used.
        if let displayName { VolumeRoute.adopt(displayName, for: resolved) }
        return resolved
    }

    /// Validate the URL about to be used, rather than following a bookmark elsewhere.
    public func validateIdentity(at resolved: URL) throws {
        var current = resolved
        current.removeAllCachedResourceValues()
        let values = try current.resourceValues(forKeys: Self.identityKeys)
        // A bookmark keeps the selected URL reachable, but it is not enough to
        // prove that a path still names the original folder. Require both
        // identity components before using a persisted location. Treating a
        // missing component as a wildcard would allow a replacement folder on
        // the same volume (or a matching file ID on another volume) through.
        guard volumeID != nil, resourceID != nil else {
            throw LocalTransferJournalError.unverifiableIdentity(name: url.lastPathComponent)
        }
        guard let volumeID,
              let resolvedVolumeID = Self.volumeIdentity(values),
              values.isDirectory == true,
              resolvedVolumeID == volumeID,
              folderMatches(fresh: values, at: resolved),
              creationDate == nil || values.creationDate == creationDate,
              FileManager.default.isReadableFile(atPath: resolved.path) else {
            throw LocalTransferJournalError.unavailable(url.lastPathComponent)
        }
    }

    /// Stored side governs: a record with a `fileID` is matched on it alone
    /// and fails closed when the fresh read has none (or the record has no
    /// birth time to back it); a record without one is matched on the
    /// device-bearing `resourceID`, today's rule, which is why an old record
    /// re-picked after a remount is still refused by design.
    /// The fresh identifier passes through the same eligibility rule as
    /// recording, so a folder moved into an excluded location is not matched
    /// on an identifier that would not have been recorded there.
    func folderMatches(fresh values: URLResourceValues, at url: URL) -> Bool {
        #if os(macOS)
        let freshFileID = Self.fileIDIfTrusted(fileIdentifier: values.fileIdentifier, volumeIsLocal: values.volumeIsLocal,
                                               isUbiquitous: values.isUbiquitousItem, creationDate: values.creationDate,
                                               path: url.resolvingSymlinksInPath().path)
        #else
        let freshFileID: UInt64? = nil
        #endif
        return folderMatches(fileID: freshFileID,
                             resourceID: values.fileResourceIdentifier.map { String(describing: $0) })
    }

    /// The same stored-governs rule against a freshly built resource.
    func folderMatches(refreshed: LocalTransferResource) -> Bool {
        folderMatches(fileID: refreshed.fileID, resourceID: refreshed.resourceID)
    }

    private func folderMatches(fileID freshFileID: UInt64?, resourceID freshResourceID: String?) -> Bool {
        if let fileID {
            guard creationDate != nil, let freshFileID, freshFileID != 0 else { return false }
            return freshFileID == fileID
        }
        guard let resourceID, let freshResourceID else { return false }
        return freshResourceID == resourceID
    }

    /// Symmetric: do two stored records name one folder? Volume and birth
    /// time must be equal (strictly, as optionals), and both must carry the
    /// same kind of folder identity: equal `fileID`s, or, for two records
    /// without one, equal `resourceID`s. A mixed old/new pair is never the
    /// same folder, and nil never matches nil. Not for stored-vs-fresh checks.
    func namesSameFolder(as other: LocalTransferResource) -> Bool {
        guard let volumeID, volumeID == other.volumeID, creationDate == other.creationDate else { return false }
        switch (fileID, other.fileID) {
        case let (mine?, theirs?):
            // A zero identifier or a missing birth time is a malformed
            // identity, never a match, as in folderMatches.
            return mine != 0 && creationDate != nil && mine == theirs
        case (nil, nil):
            guard let resourceID else { return false }
            return resourceID == other.resourceID
        default: return false
        }
    }

    static let identityKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .volumeUUIDStringKey, .fileResourceIdentifierKey, .creationDateKey,
        .volumeNameKey, .volumeTotalCapacityKey, .volumeCreationDateKey,
        .fileIdentifierKey, .volumeIsLocalKey, .isUbiquitousItemKey
    ]

    /// The volume's UUID when the file system has one. UDF volumes (ARRI Codex
    /// Compact Drives, for example) report none on macOS, so a card on one is
    /// identified by the facts its format fixed: the volume name, its total
    /// capacity and its creation date. All three must be present; a partial
    /// identity is no identity.
    static func volumeIdentity(_ values: URLResourceValues) -> String? {
        if let uuid = values.volumeUUIDString { return uuid }
        guard let name = values.volumeName, let capacity = values.volumeTotalCapacity,
              let created = values.volumeCreationDate else { return nil }
        return "volume:\(name)|\(capacity)|\(created.timeIntervalSince1970)"
    }
}

public final class LocalTransferReadAccess: Sendable {
    public let url: URL
    private let scoped: Mutex<Bool>
    init(url: URL, scoped: Bool) { self.url = url; self.scoped = Mutex(scoped) }
    public func release() {
        let wasScoped = scoped.withLock { scoped in defer { scoped = false }; return scoped }
        if wasScoped { url.stopAccessingSecurityScopedResource() }
    }
    deinit { release() }
}

public struct LocalTransferRecord: Identifiable, Codable, Sendable {
    public let id: UUID
    public let createdAt: Date
    /// Refreshable access tokens for the same immutable selection. Reauthorization
    /// replaces these only after the original volume and folder identity match.
    public var source: LocalTransferResource
    public var destinations: [LocalTransferResource]
    public let verificationMode: VerificationMode
    public let cameraSettings: CameraLabelSettings
    public fileprivate(set) var outputReservation: OffloadFolderReservation?
    // Opaque and optional so an unreadable hint can never break the journal.
    // Only local attempts write this data. Never part of a report or preset.
    fileprivate var prefixHints: Data?
    fileprivate var recoveryOperation: UUID?
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    public var offersFreshRecovery: Bool {
        canRetry && state != .queued && verificationMode == .standard && projectID == nil && projectCardID == nil
            && outputReservation != nil && prefixHints != nil && operationID != nil
    }
    /// A half copy that was moved aside no longer blocks Retry. Points that
    /// cannot be read say nothing about where it is.
    public var partialMayHoldClipName: Bool {
        guard offersFreshRecovery else { return false }
        let hints = TransferJournal.hints(self)
        return hints.isEmpty || hints.contains { $0.ticket.heldAs == nil }
    }
    #endif
    /// Every other retry goes on in the folders of the attempt before it.
    public var recoversInNewFolders: Bool { recoveryOperation != nil }
    public var runCameraSettings: CameraLabelSettings {
        var settings = cameraSettings
        settings.outputReservation = outputReservation
        return settings
    }
    public let reportSettings: ReportPrefs
    public let generateASCMHL: Bool
    public let projectID: UUID?
    public let projectCardID: UUID?
    public var revision: UInt64? = nil
    public var state: LocalTransferState = .queued
    public var startedAt: Date?
    public var endedAt: Date?
    public var copyDurationSeconds: TimeInterval? = nil
    public var verifyDurationSeconds: TimeInterval? = nil
    public var performanceTelemetry: TransferPerformanceTelemetry? = nil
    /// Local advisory for a single backup only. Never infer the link
    /// from throughput, or attach a later mount's speed to an old transfer.
    public fileprivate(set) var copyUSBLinkRate: UInt64? = nil
    /// Same order as destinations. Never reconstructed from aggregate throughput.
    public fileprivate(set) var backupWrites: [BackupWriteMeasurement]? = nil
    public var summary: String = "Ready to copy"
    /// Why the attempt failed when it has no rows to say so (not connected,
    /// refused by policy, a card read failure before any file). A
    /// `ResultFailureReason` raw value; nil for an unexplained failure and
    /// for records written before this field existed.
    public var failureReason: String? = nil
    public var results: [ResultRow] = []
    /// Added after launch; nil decodes records written by older versions.
    public var sourceFingerprint: String?
    /// A retry is a separate attempt; its predecessor remains immutable.
    public let retryOf: UUID?
    /// The reviewed predecessor's revision, saved in the same commit as the child.
    public fileprivate(set) var projectRetryRevision: UInt64?
    // Preserve a previously recorded hold even when its detector is unavailable.
    public fileprivate(set) var sourceMediaConcern: String?

    public struct ProjectRetry: Sendable {
        public let id: UUID
        public let jobID: UUID
        public let cardID: UUID
        fileprivate let revision: UInt64
    }

    /// History is newest first. Only an explicit retry of the latest attempt
    /// for this exact project card can claim its output directories.
    public func projectRetry(in history: [LocalTransferRecord]) -> ProjectRetry? {
        guard let projectID, let projectCardID, state.canRetry, state != .queued,
              !hasPendingReportRecovery,
              let current = history.first(where: { $0.projectID == projectID && $0.projectCardID == projectCardID }),
              current.id == id, current.revision == revision, current.state == state,
              !current.hasPendingReportRecovery else { return nil }
        return ProjectRetry(id: id, jobID: projectID, cardID: projectCardID, revision: revision ?? 0)
    }
    /// Selected files per destination, from the engine manifest (exclusions omitted).
    public var plannedFileCounts: [Int]?
    /// Selection-size estimate for queue progress only. Never copy evidence.
    public var estimatedSourceBytes: Int64?
    /// True only when Quick's size-only check was the sole reason the attempt
    /// could not be verified. False when reporting, coverage, or another part
    /// of the attempt also failed; nil for journals written before this field.
    public var quickOnlyUnverified: Bool? = nil
    /// Final handoffs settled; only reviewed metadata was omitted. This permits
    /// queue advancement, never a whole-card safe-to-erase verdict.
    public var expectedExclusionQueueQualification: ExpectedExclusionQueueQualification? = nil
    /// Physical drives represented by `destinations`. Nil for older records
    /// whose disk independence was never assessed.
    public var independentDestinationCount: Int?
    /// Card-relative paths of the Finder view files (`.DS_Store`) this
    /// attempt skipped. Nil when none were skipped and for records written
    /// before this field existed.
    public var skippedFinderMetadataPaths: [String]? = nil
    /// The source spelling used to name this attempt's output folders.
    /// Nil for records written before this field was introduced.
    public var runSourceURL: URL? = nil
    /// Frozen while the selected source is in scope. Only used to strip
    /// the manifest root, never to open files or authorize a later action.
    public fileprivate(set) var resolvedManifestRoot: URL? = nil
    /// Backup paths actually opened by this attempt; nil in older records.
    public var runDestinationURLs: [URL]? = nil

    /// Report files that may be published before this attempt settles.
    public var pendingReportPaths: [String]? = nil
    /// Legacy most-recent staging path, retained for older readers and callers.
    public var reportStagingPath: String? = nil {
        didSet {
            if let path = reportStagingPath {
                reportStagingPaths = Array(Set((reportStagingPaths ?? []) + [path])).sorted()
            }
        }
    }
    /// Every staging directory remains recorded until removed or proven absent.
    public var reportStagingPaths: [String]? = nil
    /// Settled exports with only unrecognized staging contents left to clean.
    public var cleanupOnlyStagingPaths: [String]? = nil
    /// Indexed by the original destination selection; paths are relative to its run root.
    public var relativeReportPaths: [RelativeReportPath]? = nil
    public var pendingWithdrawalPaths: [String]? = nil
    public var withdrawalReportsNotFound: Bool? = nil
    /// IDs and withdrawal diagnostics are absent in older History records.
    public var operationID: UUID? = nil
    public var reportPublicationID: UUID? = nil
    /// Publication-time file facts; absent in records made by older versions.
    public var reportFileFacts: [ReportFileFact]? = nil
    /// Digests of staged replacements, persisted before any rename.
    public var intendedReportFileFacts: [ReportFileFact]? = nil
    public var withdrawalReason: String? = nil
    /// Paths actually withdrawn by the latest recovery attempt, for merging.
    public var lastWithdrawnReportPaths: [String]? = nil
    public var hasPendingReportRecovery: Bool {
        state != .running && state != .queued &&
            (!(pendingWithdrawalPaths ?? []).isEmpty || !(cleanupOnlyStagingPaths ?? []).isEmpty)
    }
    public var pendingWithdrawalNote: String? {
        guard let paths = pendingWithdrawalPaths, !paths.isEmpty else { return nil }
        return TransferJournal.pendingReportExplanation + " Pending: " + paths.joined(separator: ", ") + ". " + (withdrawalReason ?? "Withdrawal could not be confirmed.")
    }
    /// Opaque app-owned project card prepared from the same results as the report.
    public var projectCardSnapshot: Data? = nil

    /// Roots used to associate saved rows with this attempt’s backups.
    public var resultDestinationURLs: [URL] { runDestinationURLs ?? destinations.map(\.url) }

    public var title: String { source.displayName ?? VolumeRoute.cardName(for: source.url) }
    public var canRetry: Bool { state.canRetry && projectID == nil }

    public init(id: UUID, createdAt: Date, source: LocalTransferResource, destinations: [LocalTransferResource],
         verificationMode: VerificationMode, cameraSettings: CameraLabelSettings, reportSettings: ReportPrefs,
         generateASCMHL: Bool = true, projectID: UUID? = nil, projectCardID: UUID? = nil,
         independentDestinationCount: Int? = nil, retryOf: UUID? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.source = source
        self.destinations = destinations
        self.verificationMode = verificationMode
        self.cameraSettings = cameraSettings
        self.reportSettings = reportSettings
        self.generateASCMHL = generateASCMHL
        self.projectID = projectID
        self.projectCardID = projectCardID
        self.independentDestinationCount = independentDestinationCount
        self.retryOf = retryOf
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, source, destinations, verificationMode, cameraSettings, reportSettings, outputReservation, prefixHints, recoveryOperation
        case generateASCMHL, projectID, projectCardID, state, startedAt, endedAt, revision
        case copyDurationSeconds, verifyDurationSeconds, performanceTelemetry, copyUSBLinkRate, backupWrites, summary, results, sourceFingerprint
        case independentDestinationCount, retryOf, projectRetryRevision, sourceMediaConcern, plannedFileCounts, quickOnlyUnverified, failureReason, estimatedSourceBytes
        case expectedExclusionQueueQualification, skippedFinderMetadataPaths, runSourceURL, resolvedManifestRoot, runDestinationURLs, pendingReportPaths, reportStagingPath, reportStagingPaths, cleanupOnlyStagingPaths, relativeReportPaths, pendingWithdrawalPaths, withdrawalReportsNotFound, operationID, reportPublicationID, reportFileFacts, intendedReportFileFacts, withdrawalReason, lastWithdrawnReportPaths, projectCardSnapshot
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        source = try c.decode(LocalTransferResource.self, forKey: .source)
        destinations = try c.decode([LocalTransferResource].self, forKey: .destinations)
        verificationMode = try c.decode(VerificationMode.self, forKey: .verificationMode)
        cameraSettings = try c.decode(CameraLabelSettings.self, forKey: .cameraSettings)
        outputReservation = try c.decodeIfPresent(OffloadFolderReservation.self, forKey: .outputReservation)
        prefixHints = try? c.decode(Data.self, forKey: .prefixHints)
        recoveryOperation = try c.decodeIfPresent(UUID.self, forKey: .recoveryOperation)
        reportSettings = try c.decode(ReportPrefs.self, forKey: .reportSettings)
        generateASCMHL = try c.decodeIfPresent(Bool.self, forKey: .generateASCMHL) ?? true
        projectID = try c.decodeIfPresent(UUID.self, forKey: .projectID)
        projectCardID = try c.decodeIfPresent(UUID.self, forKey: .projectCardID)
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision)
        state = try c.decode(LocalTransferState.self, forKey: .state)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        copyDurationSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .copyDurationSeconds)
        verifyDurationSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .verifyDurationSeconds)
        // An absent or damaged advisory must never block History or recovery.
        copyUSBLinkRate = try? c.decode(UInt64.self, forKey: .copyUSBLinkRate)
        backupWrites = try? c.decode([BackupWriteMeasurement].self, forKey: .backupWrites)
        performanceTelemetry = try c.decodeIfPresent(TransferPerformanceTelemetry.self, forKey: .performanceTelemetry)
            ?? ((copyDurationSeconds != nil || verifyDurationSeconds != nil)
                ? TransferPerformanceTelemetry(
                    copyDurationSeconds: copyDurationSeconds,
                    verifyDurationSeconds: verifyDurationSeconds
                )
                : nil)
        summary = try c.decode(String.self, forKey: .summary)
        do {
            results = try c.decode([ResultRow].self, forKey: .results)
        } catch {
            guard let repair = decoder.userInfo[JournalResultRepair.key] as? JournalResultRepair,
                  !state.showsInQueue, projectID == nil, projectCardID == nil else { throw error }
            let damagedID = id
            repair.ids.withLock { _ = $0.insert(damagedID) }
            results = []
        }
        sourceFingerprint = try c.decodeIfPresent(String.self, forKey: .sourceFingerprint)
        independentDestinationCount = try c.decodeIfPresent(Int.self, forKey: .independentDestinationCount)
        retryOf = try c.decodeIfPresent(UUID.self, forKey: .retryOf)
        projectRetryRevision = try c.decodeIfPresent(UInt64.self, forKey: .projectRetryRevision)
        sourceMediaConcern = try c.decodeIfPresent(String.self, forKey: .sourceMediaConcern)
        plannedFileCounts = try c.decodeIfPresent([Int].self, forKey: .plannedFileCounts)
        estimatedSourceBytes = try c.decodeIfPresent(Int64.self, forKey: .estimatedSourceBytes)
        quickOnlyUnverified = try c.decodeIfPresent(Bool.self, forKey: .quickOnlyUnverified)
        failureReason = try c.decodeIfPresent(String.self, forKey: .failureReason)
        skippedFinderMetadataPaths = try c.decodeIfPresent([String].self, forKey: .skippedFinderMetadataPaths)
        runSourceURL = try c.decodeIfPresent(URL.self, forKey: .runSourceURL)
        resolvedManifestRoot = try c.decodeIfPresent(URL.self, forKey: .resolvedManifestRoot)
        runDestinationURLs = try c.decodeIfPresent([URL].self, forKey: .runDestinationURLs)
        pendingReportPaths = try c.decodeIfPresent([String].self, forKey: .pendingReportPaths)
        reportStagingPath = try c.decodeIfPresent(String.self, forKey: .reportStagingPath)
        let staging = (try c.decodeIfPresent([String].self, forKey: .reportStagingPaths) ?? []) + [reportStagingPath].compactMap { $0 }
        reportStagingPaths = staging.isEmpty ? nil : Array(Set(staging)).sorted()
        cleanupOnlyStagingPaths = try c.decodeIfPresent([String].self, forKey: .cleanupOnlyStagingPaths)
        relativeReportPaths = try c.decodeIfPresent([RelativeReportPath].self, forKey: .relativeReportPaths)
        pendingWithdrawalPaths = try c.decodeIfPresent([String].self, forKey: .pendingWithdrawalPaths)
        withdrawalReportsNotFound = try c.decodeIfPresent(Bool.self, forKey: .withdrawalReportsNotFound)
        operationID = try c.decodeIfPresent(UUID.self, forKey: .operationID)
        reportPublicationID = try c.decodeIfPresent(UUID.self, forKey: .reportPublicationID)
        reportFileFacts = try c.decodeIfPresent([ReportFileFact].self, forKey: .reportFileFacts)
        intendedReportFileFacts = try c.decodeIfPresent([ReportFileFact].self, forKey: .intendedReportFileFacts)
        withdrawalReason = try c.decodeIfPresent(String.self, forKey: .withdrawalReason)
        lastWithdrawnReportPaths = try c.decodeIfPresent([String].self, forKey: .lastWithdrawnReportPaths)
        projectCardSnapshot = try c.decodeIfPresent(Data.self, forKey: .projectCardSnapshot)
        // Unknown future qualifications are not permission to advance.
        expectedExclusionQueueQualification = try? c.decodeIfPresent(
            ExpectedExclusionQueueQualification.self, forKey: .expectedExclusionQueueQualification
        )
    }
    /// Unproven skips and AppleDouble exclusions count as issues.
    public var issueCount: Int {
        let skipsProven = TransferJournal.finderMetadataSkipsProven(self)
        return results.filter { !$0.isSuccessStatus && !($0.isSkippedFinderMetadata && skipsProven) }.count
    }
}

public struct RelativeReportPath: Codable, Sendable {
    public let destinationIndex: Int
    public let path: String
    public init(destinationIndex: Int, path: String) {
        self.destinationIndex = destinationIndex
        self.path = path
    }
}

public struct ReportFileFact: Codable, Sendable {
    public let path: String
    public let size: UInt64?
    public let modificationDate: Date?
    public var sha256: String? = nil
}

public struct ReportReplacementOwnershipError: LocalizedError, Sendable {
    public let path: String
    public let changed: Bool
    public init(path: String, changed: Bool = false) { self.path = path; self.changed = changed }
    public var errorDescription: String? {
        changed ? "A file at \(path) was changed by something else and was left in place."
                : "A file at \(path) could not be verified and was left in place."
    }
}

/// Retain this lease for the entire operation, then release it (or let it deinitialize).
public final class LocalTransferAccess: Sendable {
    public let sourceURL: URL
    public let destinationURLs: [URL]
    private let scopedURLs: Mutex<[URL]>

    fileprivate init(sourceURL: URL, destinationURLs: [URL], scopedURLs: [URL]) {
        self.sourceURL = sourceURL
        self.destinationURLs = destinationURLs
        self.scopedURLs = Mutex(scopedURLs)
    }

    /// Stops access once; later calls do nothing.
    public func release() {
        let urls = scopedURLs.withLock { urls in
            defer { urls.removeAll() }
            return urls
        }
        urls.forEach { $0.stopAccessingSecurityScopedResource() }
    }

    deinit { release() }
}

public enum LocalTransferJournalError: LocalizedError, Sendable {
    case unavailable(String), invalidState, missingDestinations, unreadableJournal(String), busy
    case identityMismatch(name: String), unverifiableIdentity(name: String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let name): return "Reconnect or reselect \(name). Its original folder could not be confirmed."
        case .busy: return "Transfer history is already open in another app instance. Close it before starting another transfer."
        case .invalidState: return "This transfer cannot be started in its current state."
        case .missingDestinations: return "Choose at least one destination."
        case .unreadableJournal(let message): return "Transfer history could not be loaded: \(message)"
        case .identityMismatch(let name):
            return "\(name) is not the original folder. Pick the original drive and folder, or start a new transfer instead."
        case .unverifiableIdentity(let name):
            return "The original identity of \(name) was never recorded, so it cannot be confirmed. Start a new transfer instead."
        }
    }
}

/// Durable foreground queue and history shared by Mac, iPhone, and iPad.
/// All mutations reach disk before becoming visible. This store never starts
/// work itself. Safe to use from any thread; one process holds the file lock.
public final class TransferJournal: Sendable {
    private struct SettlementMarker: Codable {
        enum Phase: String, Codable { case writing, flushed }
        let id: UUID
        let state: LocalTransferState
        let digest: String
        // Legacy markers have no phase and cannot prove a successful flush.
        let phase: Phase?
    }

    private static func settlementMarker(for record: LocalTransferRecord, phase: SettlementMarker.Phase = .writing) throws -> SettlementMarker {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(record)).map { String(format: "%02x", $0) }.joined()
        return SettlementMarker(id: record.id, state: record.state, digest: digest, phase: phase)
    }
    /// Recovery points of the one running attempt, beside the journal.
    private struct RecoveryPoints: Codable {
        let record: UUID
        let operation: UUID
        let hints: Data
    }

    /// Only ever a plain file. Anything else at that name is not ours.
    private static func removeRecoveryPoints(_ url: URL) throws {
        try url.withUnsafeFileSystemRepresentation { path in
            var info = stat()
            guard let path, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
            guard unlink(path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private static func recoveryPointsURL(for journal: URL) -> URL {
        journal.deletingLastPathComponent().appendingPathComponent(".\(journal.lastPathComponent).recovery-points")
    }

    private struct State {
        var records: [LocalTransferRecord] = []
        var persistenceError: String?
        var loadFailed = false
        var repairPlan: JournalRepairPlan?
        var repairing = false
    }

    private let state: Mutex<State>
    /// Serializes the recovery point file, never held with drive work.
    private let recoveryPoints = Mutex(())
    private let fileURL: URL
    private let lockDescriptor: Int32
    private let afterJournalRename: (@Sendable () throws -> Void)?
    private let afterFlushedMarkerRename: (@Sendable () throws -> Void)?
    private let beforeSettlementMarkerRemoval: (@Sendable () throws -> Void)?
    private let beforeQueueOutputLookup: (@Sendable () -> Void)?

    public var records: [LocalTransferRecord] { state.withLock { $0.records } }
    public var persistenceError: String? { state.withLock { $0.persistenceError } }
    public var historyAvailable: Bool { state.withLock { !$0.loadFailed } }
    public var repairPlan: JournalRepairPlan? { state.withLock { $0.repairPlan } }

    public init(fileURL: URL? = nil, recoverReportsOnInit: Bool = true,
                afterJournalRename: (@Sendable () throws -> Void)? = nil,
                afterFlushedMarkerRename: (@Sendable () throws -> Void)? = nil,
                beforeSettlementMarkerRemoval: (@Sendable () throws -> Void)? = nil,
                beforeRecoveryPersist: (@Sendable () throws -> Void)? = nil,
                beforeQueueOutputLookup: (@Sendable () -> Void)? = nil) {
        self.beforeQueueOutputLookup = beforeQueueOutputLookup
        self.afterJournalRename = afterJournalRename
        self.afterFlushedMarkerRename = afterFlushedMarkerRename
        self.beforeSettlementMarkerRemoval = beforeSettlementMarkerRemoval
        let fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitMatch/transfer-history.json")
        let markerPrefix = ".\(fileURL.lastPathComponent).settling-"
        var initial = State()
        var lockDescriptor: Int32 = -1
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = Darwin.open(fileURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw LocalTransferJournalError.unreadableJournal("Could not lock the history file") }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(descriptor)
                throw LocalTransferJournalError.busy
            }
            lockDescriptor = descriptor
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let migrations = JournalDecodingMigrations()
                let decoder = JSONDecoder()
                decoder.userInfo[JournalDecodingMigrations.userInfoKey] = migrations
                let bytes = try Data(contentsOf: fileURL)
                var recovered: [LocalTransferRecord]
                do {
                    recovered = try decoder.decode([LocalTransferRecord].self, from: bytes)
                } catch {
                    if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                       attributes[.type] as? FileAttributeType == .typeRegular {
                        initial.repairPlan = try? Self.repairCandidate(bytes).plan
                    }
                    throw error
                }
                // A marker, report proof or queue command identifies exactly one
                // attempt. Reject ambiguity before migration or any filesystem
                // recovery, and before clients index these records by UUID.
                var ids = Set<UUID>()
                for record in recovered where !ids.insert(record.id).inserted {
                    throw LocalTransferJournalError.unreadableJournal(
                        "Duplicate transfer IDs. The history and reports were left unchanged.")
                }
                // A retry files under the name its first attempt recorded,
                // whatever has happened to the name cache since.
                for record in recovered {
                    if let name = record.source.displayName { VolumeRoute.adopt(name, for: record.source.url) }
                }
                let markerNames = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
                let markerIDs = Set(markerNames.compactMap { name -> UUID? in
                    guard name.hasPrefix(markerPrefix) else { return nil }
                    return UUID(uuidString: String(name.dropFirst(markerPrefix.count)))
                })
                let unsettledIDs = Set(markerIDs.filter { id in
                    let markerURL = fileURL.deletingLastPathComponent().appendingPathComponent(markerPrefix + id.uuidString)
                    let witness = fileURL.deletingLastPathComponent().appendingPathComponent(markerPrefix + "witness-" + id.uuidString)
                    if FileManager.default.fileExists(atPath: witness.path) { return true }
                    guard let data = try? Data(contentsOf: markerURL),
                          let marker = try? JSONDecoder().decode(SettlementMarker.self, from: data),
                          marker.id == id, let record = recovered.first(where: { $0.id == id }),
                          let expected = try? Self.settlementMarker(for: record) else { return true }
                    return marker.phase != .flushed || marker.state != expected.state || marker.digest != expected.digest
                })
                var recoveredInterruption = false
                let points = Self.recoveryPointsURL(for: fileURL)
                let saved = try? JSONDecoder().decode(RecoveryPoints.self, from: Data(contentsOf: points))
                for index in recovered.indices {
                    // Points saved during a run that never ended. They belong
                    // to exactly that attempt, and move into History here.
                    if recovered[index].state == .running {
                        let own = saved?.record == recovered[index].id && saved?.operation == recovered[index].operationID
                        recovered[index].prefixHints = own ? saved?.hints : nil
                    }
                    // Project cards have no ordinary queue runner. A crash in
                    // the gap before markRunning needs a fresh project review.
                    let abandonedProject = recovered[index].state == .queued
                        && recovered[index].projectID != nil && recovered[index].projectCardID != nil
                    if abandonedProject || recovered[index].state == .running || (unsettledIDs.contains(recovered[index].id)
                        && (recovered[index].state == .completed || recovered[index].state == .issues)) {
                        recovered[index].state = .interrupted
                        recovered[index].endedAt = Date()
                        recovered[index].summary = Self.interruptedSummary
                        if let concern = recovered[index].sourceMediaConcern { recovered[index].summary += " " + concern }
                        let paths = Array(Set((recovered[index].pendingReportPaths ?? []) + (recovered[index].reportStagingPaths ?? []))).sorted()
                        recovered[index].pendingWithdrawalPaths = paths.isEmpty ? nil : paths
                        if let paths = recovered[index].pendingWithdrawalPaths, !paths.isEmpty {
                            recovered[index].withdrawalReason = "Withdrawal has not yet been checked"
                            recovered[index].summary += Self.pendingNote + " Pending: " + paths.joined(separator: ", ") + ". Withdrawal has not yet been checked."
                        }
                        recoveredInterruption = true
                    }
                    if recovered[index].state != .queued && recovered[index].state != .running,
                       !(recovered[index].reportStagingPaths ?? []).filter({ !(recovered[index].cleanupOnlyStagingPaths ?? []).contains($0) }).isEmpty,
                       (recovered[index].pendingWithdrawalPaths ?? []).isEmpty,
                       !recovered[index].summary.contains("reports marked handled by the user") {
                        let cleanupOnly = Set(recovered[index].cleanupOnlyStagingPaths ?? [])
                        recovered[index].pendingWithdrawalPaths = recovered[index].reportStagingPaths?.filter { !cleanupOnly.contains($0) }
                        recovered[index].withdrawalReason = "Withdrawal has not yet been checked"
                        recoveredInterruption = true
                    }
                    if !recoverReportsOnInit, !(recovered[index].pendingWithdrawalPaths ?? []).isEmpty,
                       !recovered[index].summary.contains(Self.pendingNote) {
                        if recovered[index].withdrawalReason == nil { recovered[index].withdrawalReason = "Withdrawal has not yet been checked" }
                        Self.appendPendingNote(&recovered[index])
                        recoveredInterruption = true
                    }
                    if recoverReportsOnInit && !(recovered[index].pendingWithdrawalPaths ?? []).isEmpty {
                        Self.recoverReports(&recovered[index])
                        recoveredInterruption = true
                    } else if recoverReportsOnInit && !(recovered[index].cleanupOnlyStagingPaths ?? []).isEmpty {
                        Self.recoverSettledStaging(&recovered[index])
                        recoveredInterruption = true
                    }
                }
                // Publish interruption even if the recovery write fails; never display a stale running claim.
                initial.records = recovered
                if recoveredInterruption || migrations.requiresPersistence {
                    try beforeRecoveryPersist?()
                    try Self.persist(recovered, to: fileURL)
                }
                try? Self.removeRecoveryPoints(points)
                for id in markerIDs {
                    let marker = fileURL.deletingLastPathComponent().appendingPathComponent(markerPrefix + id.uuidString)
                    let witness = fileURL.deletingLastPathComponent().appendingPathComponent(markerPrefix + "witness-" + id.uuidString)
                    try? FileManager.default.removeItem(at: witness)
                    if (try? FileManager.default.removeItem(at: marker)) != nil {
                        try? DurableJSONFile.flushDirectory(fileURL.deletingLastPathComponent(), folder: "the history folder")
                    }
                }
            }
        } catch let failure as FlushAfterPublishFailure {
            // The recovered journal is the file on disk; only its durability is
            // unconfirmed. History stays writable and the warning is shown.
            initial.persistenceError = failure.localizedDescription
        } catch {
            initial.loadFailed = true
            initial.persistenceError = initial.repairPlan == nil ? error.localizedDescription
                : "Some saved file results are unreadable. Keep the cards until you’ve checked the backups again."
        }
        self.fileURL = fileURL
        self.lockDescriptor = lockDescriptor
        self.state = Mutex(initial)
    }

    private static func repairCandidate(_ bytes: Data) throws -> (plan: JournalRepairPlan, records: [LocalTransferRecord]) {
        let decoder = JSONDecoder()
        let repair = JournalResultRepair()
        decoder.userInfo[JournalResultRepair.key] = repair
        var records = try decoder.decode([LocalTransferRecord].self, from: bytes)
        let damaged = repair.ids.withLock { $0 }
        guard !damaged.isEmpty, Set(records.map(\.id)).count == records.count else {
            throw LocalTransferJournalError.invalidState
        }
        for i in records.indices where damaged.contains(records[i].id) {
            // Never lose pending report work or turn a broken project into
            // a standalone retry. Leave all of it for manual review instead.
            guard !records[i].hasPendingReportRecovery, records[i].projectCardSnapshot == nil,
                  (records[i].pendingReportPaths ?? []).isEmpty,
                  (records[i].reportStagingPaths ?? []).isEmpty else {
                throw LocalTransferJournalError.invalidState
            }
            records[i].state = .interrupted
            records[i].summary = "Saved file results were unreadable. Keep the card and verify the backups again. Earlier reports may be out of date."
            records[i].revision = (records[i].revision ?? 0) &+ 1
            records[i].sourceFingerprint = nil
            records[i].independentDestinationCount = nil
            records[i].quickOnlyUnverified = nil
            records[i].expectedExclusionQueueQualification = nil
            records[i].skippedFinderMetadataPaths = nil
            // An unknown prior fault must still prevent later whole-card clearance.
            if records[i].failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault != true {
                records[i].failureReason = nil
            }
        }
        let plan = JournalRepairPlan(affectedCount: damaged.count, recordCount: records.count,
                                     digest: Data(SHA256.hash(data: bytes)))
        return (plan, records)
    }

    /// After operator confirmation only. Keep the lifetime lock and all
    /// settlement markers. Normal startup must reconcile them before use.
    @discardableResult
    public func repairUnreadableResults(_ plan: JournalRepairPlan) throws -> URL {
        try state.withLock { state in
            guard lockDescriptor >= 0, state.loadFailed, !state.repairing, state.repairPlan == plan else {
                throw LocalTransferJournalError.invalidState
            }
            state.repairing = true
        }
        defer { state.withLock { $0.repairing = false } }
        func checkedBytes() throws -> Data {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw LocalTransferJournalError.invalidState }
            let bytes = try Data(contentsOf: fileURL)
            guard Data(SHA256.hash(data: bytes)) == plan.digest else {
                throw LocalTransferJournalError.unreadableJournal("History changed. Reopen BitMatch to review it again.")
            }
            return bytes
        }
        let original = try checkedBytes()
        let repair = try Self.repairCandidate(original)
        guard repair.plan == plan else { throw LocalTransferJournalError.invalidState }
        let parent = fileURL.deletingLastPathComponent()
        let directory = parent.appendingPathComponent("History-Recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let archive = directory.appendingPathComponent(fileURL.lastPathComponent)
        try DurableJSONFile.write(original, to: archive, what: "the original history", folder: "the recovery folder")
        try DurableJSONFile.flushDirectory(parent, folder: "the history folder")
        guard try Data(contentsOf: archive) == original, try checkedBytes() == original else {
            throw LocalTransferJournalError.invalidState
        }
        do {
            try Self.persist(repair.records, to: fileURL, afterRename: afterJournalRename)
        } catch let failure as FlushAfterPublishFailure {
            // The new file is visible, so never offer the old plan a second time.
            state.withLock {
                $0.repairPlan = nil
                $0.persistenceError = "Original History archived. The recovered history could not be confirmed. Keep the cards and reopen BitMatch."
            }
            throw failure
        }
        state.withLock {
            $0.repairPlan = nil
            $0.persistenceError = "Original History archived. Quit and reopen BitMatch to load recovered transfers."
        }
        return archive
    }

    private static let interruptedSummary = "Interrupted. Reconnect the original folders and retry to check the copies."
    public static let pendingReportExplanation = "Reports on an unavailable backup may still read safe until withdrawn. Reconnect the backup so BitMatch can withdraw them. If this backup reports no volume identity, a missing file does not prove the report is gone; this entry will not clear by itself without ownership proof."
    private static let pendingNote = " " + pendingReportExplanation

    /// Acknowledges the operator's handling of unresolved reports without changing the transfer verdict.
    public static func markingReportsHandled(_ record: LocalTransferRecord, date: Date = Date()) -> LocalTransferRecord {
        guard !(record.pendingWithdrawalPaths ?? []).isEmpty else { return record }
        var updated = record
        updated.pendingWithdrawalPaths = nil
        updated.withdrawalReason = nil
        updated.summary = updated.summary.components(separatedBy: " Reports on an unavailable backup").first ?? updated.summary
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withTimeZone]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        updated.summary += " reports marked handled by the user on \(formatter.string(from: date)); these files may still read safe: " + (record.pendingWithdrawalPaths ?? []).joined(separator: ", ") + "."
        return updated
    }

    public func markReportsHandled(id: UUID, date: Date = Date(), expectedRevision: UInt64? = nil) throws {
        try update(id: id) { record in
            if let expectedRevision, (record.revision ?? 0) != expectedRevision {
                throw LocalTransferJournalError.invalidState
            }
            record = Self.markingReportsHandled(record, date: date)
        }
    }

    /// Manual acknowledgement is a last resort, when neither volume identity
    /// nor an ownership JSON can establish what happened automatically.
    public enum ReportHandlingEligibility: Sendable {
        case eligible, ineligible, inaccessible
    }

    public static func reportHandlingEligibility(_ record: LocalTransferRecord) -> ReportHandlingEligibility {
        var accessFailed = false
        let eligible = canMarkReportsHandled(record, access: { destination, root in
            do { return try destination.beginReportAccess(at: root) }
            catch { accessFailed = true; throw error }
        })
        return eligible ? .eligible : (accessFailed ? .inaccessible : .ineligible)
    }

    public static func canMarkReportsHandled(_ record: LocalTransferRecord) -> Bool {
        if case .eligible = reportHandlingEligibility(record) { return true }
        return false
    }

    static func canMarkReportsHandled(_ record: LocalTransferRecord,
                                     access: (LocalTransferResource, URL) throws -> LocalTransferReadAccess) -> Bool {
        let paths = Array(Set((record.pendingWithdrawalPaths ?? []) + (record.reportStagingPaths ?? []))).sorted()
        guard !paths.isEmpty else { return false }
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        let jsonPaths = (record.pendingReportPaths ?? paths).filter { $0.hasSuffix(".json") }
        let checkedPaths = paths + jsonPaths + (record.reportStagingPaths ?? [])
        for path in checkedPaths {
            guard let index = roots.indices.first(where: { reportRelativePath(path, root: roots[$0]) != nil }),
                  index < record.destinations.count else { return false }
            if paths.contains(path), record.destinations[index].volumeID != nil { return false }
        }
        for index in roots.indices {
            let root = roots[index]
            let relevant = checkedPaths.contains { reportRelativePath($0, root: root) != nil }
            guard relevant else { continue }
            guard index < record.destinations.count, let scope = try? access(record.destinations[index], root) else { return false }
            defer { scope.release() }
            let resolvedRoot = scope.url.standardizedFileURL.resolvingSymlinksInPath()
            func resolve(_ path: String) -> URL? {
                guard let relative = reportRelativePath(path, root: root) else { return nil }
                let candidate = resolvedRoot.appendingPathComponent(relative).standardizedFileURL
                guard PathContainment.isStrictlyWithin(candidate.path, root: resolvedRoot.path),
                      PathContainment.isWithin(reportComparablePath(candidate.deletingLastPathComponent()), root: reportComparablePath(resolvedRoot)) else { return nil }
                return candidate
            }
            for path in jsonPaths where reportRelativePath(path, root: root) != nil {
                guard let url = resolve(path) else { return false }
                if isOwnedReportJSON(url, record: record) || withdrawnJSONCandidates(for: url, recordID: record.id).contains(where: { isOwnedReportJSON($0, record: record) }) { return false }
                for staging in record.reportStagingPaths ?? [] where reportRelativePath(staging, root: root) != nil {
                    guard let folder = resolve(staging) else { return false }
                    if ownsStagingDirectory(folder, recordID: record.id) && [url.lastPathComponent, "backup-" + url.lastPathComponent].contains(where: { isOwnedReportJSON(folder.appendingPathComponent($0), record: record) }) { return false }
                }
            }
        }
        return true
    }

    private static func reportComparablePath(_ url: URL) -> String {
        PathContainment.comparablePath(url.standardizedFileURL.resolvingSymlinksInPath().path)
    }

    static func reportRelativePath(_ path: String, root: URL) -> String? {
        let absolute = reportComparablePath(URL(fileURLWithPath: path))
        let rootPath = reportComparablePath(root)
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard absolute.hasPrefix(prefix), absolute != rootPath else { return nil }
        return String(absolute.dropFirst(prefix.count))
    }

    private static func relativePaths(_ paths: [String], record: LocalTransferRecord) -> [RelativeReportPath] {
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        return paths.compactMap { path in
            for (index, root) in roots.enumerated() {
                if let relative = reportRelativePath(path, root: root) {
                    return RelativeReportPath(destinationIndex: index, path: relative)
                }
            }
            return nil
        }
    }

    static let stagingOwnerMarker = ".bitmatch-owner"

    static func isStagingName(_ name: String, recordID: UUID) -> Bool {
        let base = ".bitmatch-staging-" + recordID.uuidString
        if name == base { return true }
        guard name.hasPrefix(base + "-") else { return false }
        let suffix = name.dropFirst(base.count + 1)
        return ReportName.validSuffix(suffix, minimum: 2)
    }

    static func ownsStagingDirectory(_ directory: URL, recordID: UUID,
                                     markerRead: (URL) throws -> Data = { try PinnedReportFile.readContents($0, maximumSize: 64) }) -> Bool {
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0, (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { return false }
        let marker = directory.appendingPathComponent(stagingOwnerMarker)
        var info = stat()
        guard lstat(marker.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let data = try? markerRead(marker), data.count <= 64,
              let text = String(data: data, encoding: .utf8) else { return false }
        return text == recordID.uuidString
    }

    enum StagingCleanupResult: Equatable {
        case removed
        case retained(String)
    }

    /// All entry operations are anchored to the opened directory, even if a
    /// different directory or a symlink is substituted at its old pathname.
    @discardableResult
    static func removeOwnedStagingDirectory(_ directory: URL, recordID: UUID, facts: [ReportFileFact],
                                            afterOpening: () throws -> Void = {},
                                            beforeNoiseRemoval: (String) throws -> Void = { _ in },
                                            afterEntryRemoval: (String) throws -> Void = { _ in },
                                            beforeDirectoryRemoval: () throws -> Void = {}) throws -> StagingCleanupResult {
        let parent = directory.deletingLastPathComponent()
        let name = directory.lastPathComponent
        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(parentFD) }
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        var opened = stat(), named = stat()
        guard fstat(fd, &opened) == 0, fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (named.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw FileOperationError.unsafeOperation("Staging directory changed")
        }
        try afterOpening()
        func same(_ a: stat, _ b: stat) -> Bool {
            a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec &&
            (b.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        }
        func snapshot(_ entry: String) throws -> (stat, String, Bool) {
            var pathInfo = stat()
            guard fstatat(fd, entry, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
                throw FileOperationError.unsafeOperation("Staging entry is not a regular file")
            }
            let file = openat(fd, entry, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(file) }
            var initial = stat(), final = stat()
            guard fstat(file, &initial) == 0, same(pathInfo, initial) else {
                throw FileOperationError.unsafeOperation("Staging entry changed")
            }
            var hash = SHA256()
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            var header: [UInt8] = []
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress!, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if count == 0 { break }
                if header.count < 4 { header.append(contentsOf: buffer.prefix(min(count, 4 - header.count))) }
                hash.update(data: Data(buffer.prefix(count)))
            }
            guard fstat(file, &final) == 0, same(initial, final) else {
                throw FileOperationError.unsafeOperation("Staging entry changed")
            }
            return (initial, hash.finalize().map { String(format: "%02x", $0) }.joined(),
                    initial.st_size >= 26 && header == [0, 5, 22, 7])
        }
        func remove(_ entry: String, expected: (stat, String, Bool)) throws {
            let current = try snapshot(entry)
            var namedEntry = stat()
            guard same(expected.0, current.0), expected.1 == current.1,
                  fstatat(fd, entry, &namedEntry, AT_SYMLINK_NOFOLLOW) == 0, same(expected.0, namedEntry) else {
                throw FileOperationError.unsafeOperation("Staging entry changed")
            }
            guard unlinkat(fd, entry, 0) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        let marker = try snapshot(stagingOwnerMarker)
        let markerDigest = SHA256.hash(data: Data(recordID.uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        guard marker.1 == markerDigest else {
            throw FileOperationError.unsafeOperation("Staging ownership marker is missing or does not match")
        }
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let entryName = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if entryName != "." && entryName != ".." { names.append(entryName) }
            errno = 0
        }
        let readError = errno
        closedir(stream)
        guard readError == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(readError)) }
        // Decide sidecar ownership before deleting reports, independent of directory order.
        var written = Set([stagingOwnerMarker])
        var writtenSnapshots: [String: (stat, String, Bool)] = [:]
        for entry in names where entry != stagingOwnerMarker {
            let report = entry.hasPrefix("backup-") ? String(entry.dropFirst(7)) : entry
            let grammar = ReportName.withdrawnName(report: report, recordID: recordID)
            guard ReportName.withdrawnReport(grammar) == report,
                  let pinned = try? snapshot(entry),
                  facts.contains(where: { URL(fileURLWithPath: $0.path).lastPathComponent == report && $0.sha256 == pinned.1 }) else { continue }
            written.insert(entry)
            writtenSnapshots[entry] = pinned
        }
        func isFinderFile(_ entry: String, pinned: (stat, String, Bool)) -> Bool {
            let file = openat(fd, entry, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { return false }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, same(pinned.0, info) else { return false }
            return (try? FinderMetadataSelection.isFinderViewFile(fd: file, size: Int64(info.st_size))) == true
        }
        let note = "unexpected file(s) in \(directory.path) were left in place"
        var unexpected = false
        var noiseRemovalFailed = false
        var removedPrimaries = Set<String>()
        let markerCompanionName = "._" + stagingOwnerMarker
        var markerCompanion: (stat, String, Bool)?
        // Process proven reports first; FAT may remove their companions as a side effect.
        let entries = names.filter { $0 != stagingOwnerMarker }.sorted {
            if written.contains($0) != written.contains($1) { return written.contains($0) }
            return $0 < $1
        }
        for entry in entries {
            let primary = entry.hasPrefix("._") ? String(entry.dropFirst(2)) : nil
            let pinned: (stat, String, Bool)
            do { pinned = try snapshot(entry) }
            catch {
                let failure = error as NSError
                if let primary, removedPrimaries.contains(primary),
                   failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT) { continue }
                unexpected = true
                continue
            }
            let sidecar = primary.map { written.contains($0) } == true && pinned.2
            let finder = entry == ".DS_Store" && isFinderFile(entry, pinned: pinned)
            let noise = sidecar || finder
            guard noise || written.contains(entry) else { unexpected = true; continue }
            do {
                if noise { try beforeNoiseRemoval(entry) }
                if entry == markerCompanionName {
                    // The sandbox can refuse direct removal of this companion.
                    // Removing its primary first lets the filesystem remove it.
                    markerCompanion = pinned
                    continue
                }
                try remove(entry, expected: noise ? pinned : writtenSnapshots[entry]!)
                if written.contains(entry) { removedPrimaries.insert(entry) }
                try afterEntryRemoval(entry)
            } catch {
                if noise { noiseRemovalFailed = true; continue }
                throw error
            }
        }
        if unexpected { return .retained(note) }
        if noiseRemovalFailed { return .retained("staging cleanup could not be completed in \(directory.path); folder retained") }
        guard fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
              (named.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw FileOperationError.unsafeOperation("Staging directory changed")
        }
        if let companion = markerCompanion {
            let current = try snapshot(markerCompanionName)
            guard same(companion.0, current.0), companion.1 == current.1 else { return .retained(note) }
        }
        try remove(stagingOwnerMarker, expected: marker)
        do {
            if let companion = markerCompanion {
                var info = stat()
                if fstatat(fd, markerCompanionName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    try remove(markerCompanionName, expected: companion)
                } else if errno != ENOENT {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
            try beforeDirectoryRemoval()
            guard unlinkat(parentFD, name, AT_REMOVEDIR) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            let markerFD = openat(fd, stagingOwnerMarker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard markerFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let bytes = Array(recordID.uuidString.utf8)
            let written = bytes.withUnsafeBytes { Darwin.write(markerFD, $0.baseAddress, $0.count) }
            close(markerFD)
            guard written == bytes.count else { throw FileOperationError.unsafeOperation("Could not restore staging ownership marker") }
            let failure = error as NSError
            if failure.domain == NSPOSIXErrorDomain, [Int(ENOTEMPTY), Int(EEXIST)].contains(failure.code) {
                return .retained(note)
            }
            throw error
        }
        return .removed
    }

    public enum ReportWithdrawalOutcome: Sendable, Equatable {
        case withdrawn
        case absentOnVerifiedBackup
        case pending(String)
    }

    /// Check the exact recorded paths before publishing or replacing reports.
    /// A bookmark may follow a moved folder; publication must not follow it
    /// while continuing to write through the old absolute path.
    public static func validateReportPublication(record: LocalTransferRecord, paths: [String]) throws {
        try validateReportPublication(record: record, paths: paths) { url in
            var fresh = url
            fresh.removeAllCachedResourceValues()
            guard let values = try? fresh.resourceValues(forKeys: LocalTransferResource.identityKeys) else { return nil }
            return LocalTransferResource.volumeIdentity(values)
        }
    }

    static func validateReportPublication(record: LocalTransferRecord, paths: [String],
                                          reportAccess: (LocalTransferResource, URL) throws -> LocalTransferReadAccess = { try $0.beginReportAccess(at: $1) },
                                          volumeIdentityAt: (URL) -> String?) throws {
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        let mappings = record.relativeReportPaths ?? relativePaths(record.pendingReportPaths ?? paths, record: record)
        func failure(_ path: String) -> NSError {
            NSError(domain: "BitMatch.ReportPublication", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The original destination or report volume could not be confirmed at \(path). Keep the card."
            ])
        }
        for path in paths {
            guard let index = roots.indices.first(where: { reportRelativePath(path, root: roots[$0]) != nil }),
                  index < record.destinations.count,
                  let relative = reportRelativePath(path, root: roots[index]), !relative.isEmpty,
                  !relative.split(separator: "/").contains("..") else { throw failure(path) }
            let destination = record.destinations[index]
            let access = try reportAccess(destination, roots[index])
            defer { access.release() }
            let root = roots[index].standardizedFileURL.resolvingSymlinksInPath()
            if destination.volumeID != nil { try destination.validateIdentity(at: root) }
            let recorded = URL(fileURLWithPath: path).standardizedFileURL
            let parent = recorded.deletingLastPathComponent().resolvingSymlinksInPath()
            let target = parent.appendingPathComponent(recorded.lastPathComponent)
            guard mappings.contains(where: { $0.destinationIndex == index && $0.path == relative }),
                  PathContainment.isStrictlyWithin(target.path, root: root.path),
                  PathContainment.isWithin(parent.path, root: root.path) else { throw failure(path) }
            guard (try? parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  destination.volumeID.map({ volumeIdentityAt(parent) == $0 }) ?? true else { throw failure(path) }
            var info = stat()
            if lstat(target.path, &info) == 0 {
                let resolved = target.resolvingSymlinksInPath()
                guard PathContainment.isStrictlyWithin(resolved.path, root: root.path),
                      destination.volumeID.map({ volumeIdentityAt(resolved) == $0 }) ?? true else { throw failure(path) }
            } else if errno != ENOENT { throw failure(path) }
        }
    }

    private static func reportFactMatches(_ record: LocalTransferRecord, path: String, url: URL) throws -> Bool {
        let pinned = try PinnedReportFile(url: url)
        let facts = ((record.reportFileFacts ?? []) + (record.intendedReportFileFacts ?? []))
            .filter { $0.path == path && ($0.sha256 != nil || $0.size != nil || $0.modificationDate != nil) }
        // Legacy records have no per-file facts; the ownership JSON proves the set.
        guard !facts.isEmpty else { return true }
        return facts.contains { fact in
            if let size = fact.size, pinned.size != size { return false }
            if let digest = fact.sha256 { return pinned.sha256 == digest }
            if let date = fact.modificationDate, pinned.modificationDate != date { return false }
            return true
        }
    }

    /// A path alone is never evidence that its current occupant belongs to this run.
    public static func validateReportReplacement(record: LocalTransferRecord, paths: [String], target: String) throws {
        try validateReportPublication(record: record, paths: paths)
        func mismatch() -> ReportReplacementOwnershipError { ReportReplacementOwnershipError(path: target) }
        guard paths.contains(target), let jsonPath = paths.first(where: { $0.hasSuffix(".json") }),
              paths.filter({ $0.hasSuffix(".json") }).count == 1,
              let data = try? PinnedReportFile.readContents(URL(fileURLWithPath: jsonPath)),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawID = object["jobId"] as? String, let id = UUID(uuidString: rawID),
              (record.reportPublicationID.map { $0 == id } ?? [record.id, record.operationID].compactMap { $0 }.contains(id)),
              record.runSourceURL == nil || ((object["source"] as? [String: Any])?["path"] as? String) == record.runSourceURL?.path else { throw mismatch() }
        let json = URL(fileURLWithPath: jsonPath)
        let jsonMatches: Bool
        do { jsonMatches = try reportFactMatches(record, path: jsonPath, url: json) }
        catch { throw ReportReplacementOwnershipError(path: jsonPath) }
        guard jsonMatches else { throw ReportReplacementOwnershipError(path: jsonPath, changed: true) }
        let file = URL(fileURLWithPath: target)
        let stem = json.deletingPathExtension().lastPathComponent
        guard file.deletingLastPathComponent().standardizedFileURL == json.deletingLastPathComponent().standardizedFileURL,
              file.lastPathComponent.hasPrefix(stem + "."),
              let attrs = try? FileManager.default.attributesOfItem(atPath: target),
              attrs[.type] as? FileAttributeType == .typeRegular else { throw mismatch() }
        let targetMatches: Bool
        do { targetMatches = try reportFactMatches(record, path: target, url: file) }
        catch { throw ReportReplacementOwnershipError(path: target) }
        guard targetMatches else { throw ReportReplacementOwnershipError(path: target, changed: true) }
    }

    /// Withdraw only recorded files on the original, identity-checked backup.
    /// The ownership JSON is moved last so a partial withdrawal remains retryable.
    public static func withdrawReports(record: LocalTransferRecord, paths: [String],
                                       didWithdraw: (String, String) -> Void = { _, _ in }) -> [String: ReportWithdrawalOutcome] {
        withdrawReports(record: record, paths: paths, volumeIdentityAt: { url in
            var url = url
            url.removeAllCachedResourceValues()
            guard let values = try? url.resourceValues(forKeys: LocalTransferResource.identityKeys) else { return nil }
            return LocalTransferResource.volumeIdentity(values)
        }, didWithdraw: didWithdraw)
    }

    private static func withdrawnJSONCandidates(for publicURL: URL, recordID: UUID) -> [URL] {
        let parent = publicURL.deletingLastPathComponent()
        let base = ReportName.withdrawnName(report: publicURL.lastPathComponent, recordID: recordID)
        return ((try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [])
            .filter { url in
                let name = url.lastPathComponent
                if name == base { return true }
                guard name.hasPrefix(base + "-") else { return false }
                let suffix = name.dropFirst(base.count + 1)
                return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func isOwnedReportJSON(_ url: URL, record: LocalTransferRecord) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let data = try? PinnedReportFile.readContents(url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawID = object["jobId"] as? String, let id = UUID(uuidString: rawID) else { return false }
        let accepted = record.reportPublicationID.map { Set([$0]) } ?? Set([record.id, record.operationID].compactMap { $0 })
        return accepted.contains(id) && (record.runSourceURL == nil || ((object["source"] as? [String: Any])?["path"] as? String) == record.runSourceURL?.path)
    }

    static func withdrawReports(record: LocalTransferRecord, paths: [String],
                                beforeWithdrawalMove: (URL) -> Void = { _ in },
                                volumeIdentityAt: (URL) -> String?,
                                reportAccessChanged: (Bool) -> Void = { _ in },
                                beforeStagingAccess: (URL) throws -> Void = { _ in },
                                reportAccess: (LocalTransferResource, URL) throws -> LocalTransferReadAccess = { try $0.beginReportAccess(at: $1) },
                                didWithdraw: (String, String) -> Void = { _, _ in }) -> [String: ReportWithdrawalOutcome] {
        // A damaged history may repeat paths, including canonically
        // equivalent spellings. Never move a file on ambiguous evidence.
        let recordedPaths = record.pendingReportPaths ?? paths
        guard Set(paths).count == paths.count, Set(recordedPaths).count == recordedPaths.count else {
            return Dictionary(paths.map { ($0, ReportWithdrawalOutcome.pending("Duplicate report paths in history")) },
                              uniquingKeysWith: { first, _ in first })
        }
        let stagingPaths = paths.filter { isStagingName(URL(fileURLWithPath: $0).lastPathComponent, recordID: record.id) }
        if !stagingPaths.isEmpty {
            let rest = paths.filter { !stagingPaths.contains($0) }
            var outcomes = rest.isEmpty ? [:] : withdrawReports(record: record, paths: rest, beforeWithdrawalMove: beforeWithdrawalMove, volumeIdentityAt: volumeIdentityAt, reportAccessChanged: reportAccessChanged, beforeStagingAccess: beforeStagingAccess, reportAccess: reportAccess, didWithdraw: didWithdraw)
            let unexaminedPending = (record.pendingWithdrawalPaths ?? []).contains { candidate in
                !stagingPaths.contains(candidate) && !rest.contains(candidate)
            }
            for path in stagingPaths {
                if unexaminedPending || outcomes.values.contains(where: { if case .pending = $0 { return true }; return false }) {
                    outcomes[path] = .pending("Public report withdrawal is still pending; staging proof retained")
                    continue
                }
                let recordedURL = URL(fileURLWithPath: path).standardizedFileURL
                do {
                    let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
                    let originalRoots = record.destinations.map(\.url)
                    let matches = roots.indices.filter { index in
                        let parents = [roots[index]] + (originalRoots.indices.contains(index) ? [originalRoots[index]] : [])
                        return parents.contains { reportComparablePath($0.appendingPathComponent("Reports", isDirectory: true))
                            == reportComparablePath(recordedURL.deletingLastPathComponent()) }
                    }
                    guard matches.count == 1, let index = matches.first, record.destinations.indices.contains(index) else {
                        throw FileOperationError.unsafeOperation("Invalid staging location")
                    }
                    let access = try reportAccess(record.destinations[index], roots[index])
                    reportAccessChanged(true)
                    defer { access.release(); reportAccessChanged(false) }
                    let currentRoot = access.url.standardizedFileURL.resolvingSymlinksInPath()
                    let url = currentRoot.appendingPathComponent("Reports", isDirectory: true).appendingPathComponent(recordedURL.lastPathComponent)
                    try beforeStagingAccess(url)
                    var stagingRecord = record
                    var currentRoots = roots
                    currentRoots[index] = currentRoot
                    stagingRecord.runDestinationURLs = currentRoots
                    stagingRecord.pendingReportPaths = [url.path]
                    stagingRecord.relativeReportPaths = nil
                    try validateReportPublication(record: stagingRecord, paths: [url.path], reportAccess: reportAccess, volumeIdentityAt: volumeIdentityAt)
                    var info = stat()
                    if lstat(url.path, &info) != 0 {
                        guard errno == ENOENT else { throw FileOperationError.unsafeOperation("Cannot inspect staging directory") }
                        if record.destinations[index].volumeID == nil {
                            let parent = url.deletingLastPathComponent()
                            let jsons = (record.pendingReportPaths ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }.filter {
                                $0.pathExtension == "json" && reportComparablePath($0.deletingLastPathComponent()) == reportComparablePath(parent)
                            }
                            let hasProof = jsons.contains { json in
                                var info = stat()
                                if lstat(json.path, &info) == 0 { return isOwnedReportJSON(json, record: record) }
                                guard errno == ENOENT else { return false }
                                return withdrawnJSONCandidates(for: json, recordID: record.id).contains { isOwnedReportJSON($0, record: record) }
                            }
                            guard hasProof else { throw FileOperationError.unsafeOperation("destination identity unavailable; cannot confirm the report is gone") }
                        }
                        outcomes[path] = .absentOnVerifiedBackup
                    } else {
                        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                            throw FileOperationError.unsafeOperation("Staging path is not a directory")
                        }
                        guard ownsStagingDirectory(url, recordID: record.id) else {
                            throw FileOperationError.unsafeOperation("Staging ownership marker is missing or does not match")
                        }
                        let cleanup = try removeOwnedStagingDirectory(url, recordID: record.id,
                            facts: ((record.intendedReportFileFacts ?? []) + (record.reportFileFacts ?? [])).filter {
                                let parent = URL(fileURLWithPath: $0.path).deletingLastPathComponent()
                                return reportComparablePath(parent) == reportComparablePath(recordedURL.deletingLastPathComponent())
                                    || reportComparablePath(parent) == reportComparablePath(url.deletingLastPathComponent())
                            })
                        switch cleanup {
                        case .removed: outcomes[path] = .withdrawn
                        case .retained(let note): outcomes[path] = .pending(note)
                        }
                    }
                } catch { outcomes[path] = .pending(error.localizedDescription) }
            }
            return outcomes
        }
        let stagingJSONs: [String] = (record.reportStagingPaths ?? []).flatMap { path -> [String] in
            let directory = URL(fileURLWithPath: path)
            let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
            guard isStagingName(directory.lastPathComponent, recordID: record.id),
                  roots.contains(where: { reportComparablePath($0.appendingPathComponent("Reports"))
                      == reportComparablePath(directory.deletingLastPathComponent()) }) else { return [] }
            return recordedPaths.filter { $0.hasSuffix(".json") }.flatMap { path in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return [directory.appendingPathComponent(name).path, directory.appendingPathComponent("backup-" + name).path]
            }
        }
        let allPaths = recordedPaths + stagingJSONs
        func isStaging(_ url: URL) -> Bool {
            let name = url.deletingLastPathComponent().lastPathComponent
            return name.hasPrefix(".BitMatch-report-staging-") || isStagingName(name, recordID: record.id)
        }
        func isPublicJSON(_ path: String) -> Bool {
            let url = URL(fileURLWithPath: path)
            return url.pathExtension == "json" && !isStaging(url)
        }
        let publicJSONs = allPaths.filter(isPublicJSON)
        if publicJSONs.count > 1 {
            var outcomes = Dictionary(uniqueKeysWithValues: paths.map { ($0, ReportWithdrawalOutcome.pending("No matching report ownership JSON")) })
            for jsonPath in publicJSONs {
                let json = URL(fileURLWithPath: jsonPath)
                let parent = json.deletingLastPathComponent().standardizedFileURL
                // Match the complete stem. Day.json cannot authorize Day.2.pdf
                // or backup-Day.pdf. A prefix match could also pass the same
                // two JSONs back into this branch indefinitely.
                let stem = json.deletingPathExtension().lastPathComponent
                let members = allPaths.filter { path in
                    let url = URL(fileURLWithPath: path)
                    let folder = url.deletingLastPathComponent().standardizedFileURL
                    let inStaging = (folder.lastPathComponent.hasPrefix(".BitMatch-report-staging-") || isStagingName(folder.lastPathComponent, recordID: record.id)) && folder.deletingLastPathComponent() == parent
                    let name: String
                    if url.pathExtension == "txt" {
                        // EvidenceWriter emits a compound extension. Strip only an
                        // exact, supported algorithm suffix, never a dotted stem.
                        guard let suffix = ChecksumAlgorithm.allCases
                            .map({ ".\($0.rawValue.lowercased()).txt" })
                            .first(where: { url.lastPathComponent.hasSuffix($0) }) else { return false }
                        name = String(url.lastPathComponent.dropLast(suffix.count))
                    } else {
                        name = url.deletingPathExtension().lastPathComponent
                    }
                    if folder == parent { return name == stem }
                    return inStaging && (name == stem || name == "backup-" + stem)
                }
                // Different path spellings can still resolve to the same
                // parent. The recursive call must have exactly one owner.
                guard members.filter(isPublicJSON).count == 1 else { continue }
                let selected = paths.filter { members.contains($0) }
                guard !selected.isEmpty else { continue }
                var snapshot = record
                snapshot.pendingReportPaths = members.filter { !stagingJSONs.contains($0) }
                snapshot.relativeReportPaths = nil
                outcomes.merge(withdrawReports(record: snapshot, paths: selected, beforeWithdrawalMove: beforeWithdrawalMove, volumeIdentityAt: volumeIdentityAt, reportAccessChanged: reportAccessChanged, beforeStagingAccess: beforeStagingAccess, reportAccess: reportAccess, didWithdraw: didWithdraw)) { _, new in new }
            }
            return outcomes
        }
        let mappings = (record.relativeReportPaths ?? relativePaths(recordedPaths, record: record))
            + relativePaths(stagingJSONs, record: record)
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        var outcomes: [String: ReportWithdrawalOutcome] = [:]
        for path in paths { outcomes[path] = .pending("Recorded path could not be mapped to a confirmed destination") }
        for (index, root) in roots.enumerated() {
            let group = paths.filter { reportRelativePath($0, root: root) != nil }
            guard !group.isEmpty else { continue }
            func fail(_ paths: [String], _ reason: String) {
                for path in paths { outcomes[path] = .pending(reason) }
            }
            guard index < record.destinations.count else { fail(group, "Destination is unknown"); continue }
            let destination = record.destinations[index]
            let access: LocalTransferReadAccess
            do { access = try reportAccess(destination, root) }
            catch { fail(group, "Destination could not be confirmed: \(error.localizedDescription)"); continue }
            reportAccessChanged(true)
            defer { access.release(); reportAccessChanged(false) }
            let rootURL = access.url.standardizedFileURL.resolvingSymlinksInPath()
            func resolved(_ original: String) -> URL? {
                guard let relative = reportRelativePath(original, root: root),
                      !relative.isEmpty, !relative.split(separator: "/").contains("..") else { return nil }
                let candidate = rootURL.appendingPathComponent(relative).standardizedFileURL
                let recorded = URL(fileURLWithPath: original).standardizedFileURL
                let fallback = FileManager.default.fileExists(atPath: recorded.path)
                    && reportComparablePath(recorded.deletingLastPathComponent()) == reportComparablePath(rootURL.appendingPathComponent("Reports"))
                guard mappings.contains(where: { $0.destinationIndex == index && $0.path == relative }) || fallback,
                      PathContainment.isStrictlyWithin(candidate.path, root: rootURL.path),
                      PathContainment.isWithin(reportComparablePath(candidate.deletingLastPathComponent()), root: reportComparablePath(rootURL)) else { return nil }
                return candidate
            }
            // Recheck the root and the actual parent volume before any ENOENT
            // conclusion or move. A missing parent is never proof of absence.
            func verifiedParent(_ url: URL) -> Bool {
                do {
                    if destination.volumeID != nil { try destination.validateIdentity(at: rootURL) }
                    guard (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                    let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                    guard PathContainment.isWithin(parent.path, root: rootURL.path),
                          (try? parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                          destination.volumeID.map({ volumeIdentityAt(parent) == $0 }) ?? true else { return false }
                    var info = stat()
                    if lstat(url.path, &info) == 0 {
                        let target = url.resolvingSymlinksInPath()
                        return PathContainment.isStrictlyWithin(target.path, root: rootURL.path)
                            && (destination.volumeID.map({ volumeIdentityAt(target) == $0 }) ?? true)
                    }
                    return errno == ENOENT
                } catch { return false }
            }
            func absent(_ url: URL) -> Bool {
                guard verifiedParent(url) else { return false }
                var info = stat()
                guard lstat(url.path, &info) != 0, errno == ENOENT else { return false }
                return verifiedParent(url)
            }
            for path in group {
                guard let url = resolved(path) else { fail([path], "Recorded path could not be mapped to the confirmed destination \(rootURL.path)"); continue }
                guard verifiedParent(url) else { fail([path], "Report parent or its volume could not be confirmed at \(url.path)"); continue }
                if absent(url) {
                    if destination.volumeID != nil {
                        outcomes[path] = .absentOnVerifiedBackup
                    } else {
                        fail([path], "destination identity unavailable; cannot confirm the report is gone")
                    }
                }
            }
            let outstanding = group.filter { if case .pending = outcomes[$0] { return true }; return false }
            guard !outstanding.isEmpty else { continue }
            let jsonPaths = allPaths.filter {
                reportRelativePath($0, root: root) != nil && $0.hasSuffix(".json")
                    && !isStaging(URL(fileURLWithPath: $0))
            }
            guard jsonPaths.count == 1 else {
                for path in outstanding {
                    if destination.volumeID == nil, let url = resolved(path), absent(url) {
                        fail([path], "destination identity unavailable; cannot confirm the report is gone")
                    } else {
                        fail([path], "Recorded ownership JSON or report parent could not be confirmed: " + path)
                    }
                }
                continue
            }
            let acceptedIDs = record.reportPublicationID.map { Set([$0]) }
                ?? Set([record.id, record.operationID].compactMap { $0 })
            let publicJSON = URL(fileURLWithPath: jsonPaths[0])
            // Staging proof is inspected only while this destination's scope is held.
            let stagedCandidates = allPaths.filter { path in
                guard let url = resolved(path), isStaging(url),
                      (try? beforeStagingAccess(url)) != nil,
                      ownsStagingDirectory(url.deletingLastPathComponent(), recordID: record.id) else { return false }
                return [publicJSON.lastPathComponent, "backup-" + publicJSON.lastPathComponent].contains(url.lastPathComponent)
            }
            // A staged JSON can prove a partially published stem only when the
            // public JSON is absent. A foreign public occupant always wins.
            let publicIsAbsent = resolved(jsonPaths[0]).map { absent($0) } ?? false
            let hiddenCandidates: [URL] = publicIsAbsent ? resolved(jsonPaths[0]).map { withdrawnJSONCandidates(for: $0, recordID: record.id) } ?? [] : []
            let jsonCandidates = [jsonPaths[0]] + (publicIsAbsent ? stagedCandidates : [])
            var ownership: String?
            var ownershipURL: URL?
            var ownershipFailure: String?
            for path in jsonCandidates {
                guard let url = resolved(path), verifiedParent(url) else {
                    if ownershipFailure == nil { ownershipFailure = "Recorded ownership JSON or report parent could not be confirmed at \(path)" }
                    continue
                }
                let data: Data
                do {
                    if isStaging(url) { try beforeStagingAccess(url) }
                    data = try PinnedReportFile.readContents(url)
                }
                catch {
                    if ownershipFailure == nil { ownershipFailure = "ownership JSON could not be read at \(url.path): \(error.localizedDescription)" }
                    continue
                }
                guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let rawID = object["jobId"] as? String, let id = UUID(uuidString: rawID) else {
                    if ownershipFailure == nil { ownershipFailure = "Ownership JSON is unreadable or incomplete at \(url.path)" }
                    continue
                }
                guard acceptedIDs.contains(id),
                      record.runSourceURL == nil || ((object["source"] as? [String: Any])?["path"] as? String) == record.runSourceURL?.path else {
                    if ownershipFailure == nil { ownershipFailure = "ownership does not match this run at \(url.path)" }
                    continue
                }
                if path == jsonPaths[0] {
                    do {
                        guard try reportFactMatches(record, path: path, url: url) else {
                            ownershipFailure = "Ownership JSON was changed by something else at \(url.path)"
                            continue
                        }
                    } catch {
                        ownershipFailure = "Ownership JSON could not be verified at \(url.path)"
                        continue
                    }
                }
                ownership = path
                ownershipURL = url
                break
            }
            if ownership == nil {
                for candidate in hiddenCandidates where verifiedParent(candidate) && isOwnedReportJSON(candidate, record: record) && ((try? reportFactMatches(record, path: jsonPaths[0], url: candidate)) == true) {
                    ownership = jsonPaths[0]
                    ownershipURL = candidate
                    break
                }
            }
            guard let ownership, let json = ownershipURL else {
                for path in outstanding {
                    if destination.volumeID == nil, let url = resolved(path), absent(url) {
                        fail([path], "destination identity unavailable; cannot confirm the report is gone")
                    } else {
                        fail([path], ownershipFailure ?? "Recorded ownership JSON could not be confirmed: " + path)
                    }
                }
                continue
            }
            for path in outstanding.sorted(by: { ($0 == ownership ? 1 : 0) < ($1 == ownership ? 1 : 0) }) {
                guard let url = resolved(path), verifiedParent(url), verifiedParent(json) else {
                    fail([path], "Report parent or its volume could not be confirmed"); continue
                }
                if absent(url) {
                    outcomes[path] = .absentOnVerifiedBackup
                    continue
                }
                if url.deletingLastPathComponent().lastPathComponent.hasPrefix(".BitMatch-report-staging-") {
                    do { try FileManager.default.removeItem(at: url); outcomes[path] = .withdrawn }
                    catch { fail([path], "\(url.path): \(error.localizedDescription)") }
                    continue
                }
                let pinned: PinnedReportFile
                do { pinned = try PinnedReportFile(url: url) }
                catch is PinnedReportFile.IdentityChanged { fail([path], "A file at \(url.path) was changed by something else and was left in place."); continue }
                catch { fail([path], "A file at \(url.path) could not be verified and was left in place: \(error.localizedDescription)"); continue }
                let facts = ((record.reportFileFacts ?? []) + (record.intendedReportFileFacts ?? []))
                    .filter { $0.path == path && ($0.sha256 != nil || $0.size != nil || $0.modificationDate != nil) }
                let matches = facts.isEmpty || facts.contains { fact in
                    if let size = fact.size, size != pinned.size { return false }
                    if let digest = fact.sha256 { return digest == pinned.sha256 }
                    if let date = fact.modificationDate, date != pinned.modificationDate { return false }
                    return true
                }
                guard matches else {
                    fail([path], "A file at \(url.path) was changed by something else and was left in place.")
                    continue
                }
                beforeWithdrawalMove(url)
                do {
                    let hidden = try pinned.withdraw(recordID: record.id)
                    didWithdraw(path, hidden.path)
                    outcomes[path] = .withdrawn
                } catch let error as PinnedReportFile.ActionFailed {
                    fail([path], error.localizedDescription)
                } catch is PinnedReportFile.IdentityChanged {
                    fail([path], "A file at \(url.path) was changed by something else and was left in place.")
                } catch is CancellationError {
                    fail([path], "Report withdrawal was cancelled; the file was left in place.")
                } catch {
                    fail([path], "A file at \(url.path) could not be verified and was left in place: \(error.localizedDescription)")
                }
            }
        }
        return outcomes
    }

    /// Settled reports remain public; retry only the recorded cleanup directories.
    private static func recoverSettledStaging(_ record: inout LocalTransferRecord) {
        let paths = record.cleanupOnlyStagingPaths ?? []
        guard !paths.isEmpty else { return }
        let outcomes = withdrawReports(record: record, paths: paths)
        let retained = paths.filter { outcomes[$0] != .withdrawn && outcomes[$0] != .absentOnVerifiedBackup }
        let removed = Set(paths).subtracting(retained)
        record.cleanupOnlyStagingPaths = retained.isEmpty ? nil : retained
        let staging = (record.reportStagingPaths ?? []).filter { !removed.contains($0) }
        record.reportStagingPaths = staging.isEmpty ? nil : staging
        record.reportStagingPath = staging.last
        for path in removed {
            let old = "unexpected file(s) in \(path) were left in place"
            let date = ISO8601DateFormatter().string(from: Date())
            let replacement = "staging folder removed on \(date)"
            record.summary = record.summary.replacingOccurrences(of: old, with: replacement)
            let failedCleanup = "staging cleanup could not be completed in \(path); folder retained"
            record.summary = record.summary.replacingOccurrences(of: failedCleanup, with: replacement)
        }
        for path in retained {
            guard case .pending(let note) = outcomes[path], !record.summary.contains(note) else { continue }
            record.summary += " " + note + "."
        }
    }

    /// The recorded paths, not filename conventions, define the withdrawal set.
    private static func recoverReports(_ record: inout LocalTransferRecord) {
        let paths = Array(Set((record.pendingWithdrawalPaths ?? []) + (record.reportStagingPaths ?? []))).sorted()
        var hiddenPaths: [String: String] = [:]
        let outcomes = withdrawReports(record: record, paths: paths, volumeIdentityAt: { url in
            var url = url
            url.removeAllCachedResourceValues()
            guard let values = try? url.resourceValues(forKeys: LocalTransferResource.identityKeys) else { return nil }
            return LocalTransferResource.volumeIdentity(values)
        }, didWithdraw: { hiddenPaths[$0] = $1 })
        let unresolved = paths.filter { if case .pending = outcomes[$0] { return true }; return false }
        let withdrawn = paths.filter { outcomes[$0] == .withdrawn }
        record.lastWithdrawnReportPaths = withdrawn.map { hiddenPaths[$0] ?? $0 }
        let absent = paths.filter { outcomes[$0] == .absentOnVerifiedBackup }
        let reasons = unresolved.compactMap { path -> String? in
            guard case .pending(let reason) = outcomes[path] else { return nil }
            return "\(path): \(reason)"
        }
        record.pendingWithdrawalPaths = unresolved.isEmpty ? nil : unresolved
        let remainingStaging = (record.reportStagingPaths ?? []).filter {
            outcomes[$0] != .withdrawn && outcomes[$0] != .absentOnVerifiedBackup
        }
        record.reportStagingPaths = remainingStaging.isEmpty ? nil : remainingStaging
        record.reportStagingPath = remainingStaging.last
        let cleanupOnly = (record.cleanupOnlyStagingPaths ?? []).filter { remainingStaging.contains($0) }
        record.cleanupOnlyStagingPaths = cleanupOnly.isEmpty ? nil : cleanupOnly
        record.withdrawalReason = unresolved.isEmpty ? nil : reasons.joined(separator: "; ")
        record.summary = record.summary.components(separatedBy: " Reports on an unavailable backup").first ?? record.summary
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        func matchedByPath(_ path: String) -> Bool {
            roots.indices.contains { $0 < record.destinations.count && record.destinations[$0].volumeID == nil && reportRelativePath(path, root: roots[$0]) != nil }
        }
        if !withdrawn.isEmpty { record.summary += " Unsettled reports were withdrawn: " + withdrawn.joined(separator: ", ") + "." }
        let verifiedAbsent = absent.filter { !matchedByPath($0) }
        let pathAbsent = absent.filter(matchedByPath)
        if !verifiedAbsent.isEmpty { record.summary += " Reports found absent on the verified backup: " + verifiedAbsent.joined(separator: ", ") + "." }
        if !pathAbsent.isEmpty { record.summary += " Reports found absent at the recorded destination path: " + pathAbsent.joined(separator: ", ") + "." }
        if (withdrawn + absent).contains(where: matchedByPath),
           !record.summary.contains("Destination identity unavailable; matched by path.") {
            record.summary += " Destination identity unavailable; matched by path."
        }
        if !unresolved.isEmpty {
            record.summary += pendingNote + " Pending: " + unresolved.joined(separator: ", ") + ". " + (record.withdrawalReason ?? "Withdrawal could not be confirmed.")
        }
    }

    public func retryPendingReportWithdrawals(id: UUID) throws {
        guard let snapshot = records.first(where: { $0.id == id && $0.hasPendingReportRecovery }) else { return }
        var recovered = snapshot
        if (snapshot.pendingWithdrawalPaths ?? []).isEmpty { Self.recoverSettledStaging(&recovered) }
        else { Self.recoverReports(&recovered) }
        guard Self.withdrawalChanged(snapshot, recovered) else { return }
        try applyWithdrawalRecovery(id: id, snapshot: snapshot, recovered: recovered)
    }

    @MainActor
    @discardableResult
    public func retryPendingReportWithdrawalsAsync(id: UUID, beforeIO: (@Sendable () -> Void)? = nil) async throws -> Bool {
        guard let snapshot = records.first(where: { $0.id == id && $0.hasPendingReportRecovery }) else { return false }
        let recovered = await Self.recoverPendingWithdrawals(snapshot, beforeIO: beforeIO)
        guard Self.withdrawalChanged(snapshot, recovered) else { return false }
        try applyWithdrawalRecovery(id: id, snapshot: snapshot, recovered: recovered)
        return true
    }

    public static func recoverPendingWithdrawals(_ snapshot: LocalTransferRecord, beforeIO: (@Sendable () -> Void)? = nil) async -> LocalTransferRecord {
        let worker = Task.detached {
            beforeIO?()
            var recovered = snapshot
            if (snapshot.pendingWithdrawalPaths ?? []).isEmpty { Self.recoverSettledStaging(&recovered) }
            else { Self.recoverReports(&recovered) }
            return recovered
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func withdrawalChanged(_ a: LocalTransferRecord, _ b: LocalTransferRecord) -> Bool {
        a.pendingWithdrawalPaths != b.pendingWithdrawalPaths || a.reportStagingPaths != b.reportStagingPaths || a.cleanupOnlyStagingPaths != b.cleanupOnlyStagingPaths || a.withdrawalReason != b.withdrawalReason || a.summary != b.summary
    }

    /// Apply only the paths examined by this attempt to the latest record.
    public static func mergeWithdrawalRecovery(current: LocalTransferRecord, snapshot: LocalTransferRecord,
                                                recovered: LocalTransferRecord) -> LocalTransferRecord {
        var merged = current
        if (snapshot.pendingWithdrawalPaths ?? []).isEmpty, !(snapshot.cleanupOnlyStagingPaths ?? []).isEmpty {
            // Never apply an old cleanup result to a later export that reused
            // a staging name while this asynchronous I/O was in flight.
            guard current.revision == snapshot.revision, current.state == snapshot.state,
                  (current.pendingWithdrawalPaths ?? []).isEmpty else { return current }
            merged.reportStagingPaths = recovered.reportStagingPaths
            merged.reportStagingPath = recovered.reportStagingPath
            merged.cleanupOnlyStagingPaths = recovered.cleanupOnlyStagingPaths
            merged.summary = recovered.summary
            return merged
        }
        let handled = Set((snapshot.pendingWithdrawalPaths ?? []) + (snapshot.reportStagingPaths ?? []))
        let unresolved = Set(recovered.pendingWithdrawalPaths ?? [])
        let currentPending = current.pendingWithdrawalPaths ?? []
        let currentPaths = Array(Set(currentPending + (current.reportStagingPaths ?? []))).sorted()
        guard currentPending.contains(where: { handled.contains($0) }) else {
            if current.summary.contains("reports marked handled by the user"),
               let paths = recovered.lastWithdrawnReportPaths, !paths.isEmpty {
                merged.summary += " Reports withdrawn after the user marked them handled: " + paths.joined(separator: ", ") + "."
            }
            return merged
        }
        let remaining = currentPaths.filter { !handled.contains($0) || unresolved.contains($0) }
        merged.pendingWithdrawalPaths = remaining.isEmpty ? nil : remaining
        merged.lastWithdrawnReportPaths = recovered.lastWithdrawnReportPaths
        let removedStaging = Set(snapshot.reportStagingPaths ?? []).subtracting(recovered.reportStagingPaths ?? [])
        let remainingStaging = (current.reportStagingPaths ?? []).filter { !removedStaging.contains($0) }
        merged.reportStagingPaths = remainingStaging.isEmpty ? nil : remainingStaging
        merged.reportStagingPath = remainingStaging.last
        let cleanupOnly = (current.cleanupOnlyStagingPaths ?? []).filter { remainingStaging.contains($0) }
        merged.cleanupOnlyStagingPaths = cleanupOnly.isEmpty ? nil : cleanupOnly
        let otherPending = currentPaths.contains { !handled.contains($0) }
        let reasons = [otherPending ? current.withdrawalReason : nil,
                       !unresolved.isEmpty ? recovered.withdrawalReason : nil].compactMap { $0 }
        merged.withdrawalReason = remaining.isEmpty ? nil : (reasons.isEmpty ? "Withdrawal has not yet been checked" : reasons.joined(separator: "; "))
        let notePrefix = " Reports on an unavailable backup"
        let base = snapshot.summary.components(separatedBy: notePrefix).first ?? snapshot.summary
        let recoveredBase = recovered.summary.components(separatedBy: notePrefix).first ?? recovered.summary
        let outcome = recoveredBase.hasPrefix(base) ? String(recoveredBase.dropFirst(base.count)) : ""
        merged.summary = (current.summary.components(separatedBy: notePrefix).first ?? current.summary) + outcome
        appendPendingNote(&merged)
        return merged
    }

    public func applyWithdrawalRecovery(id: UUID, snapshot: LocalTransferRecord, recovered: LocalTransferRecord) throws {
        try update(id: id) { record in
            record = Self.mergeWithdrawalRecovery(current: record, snapshot: snapshot, recovered: recovered)
        }
    }

    private struct AdvancedOverride: Error {}

    @discardableResult
    public func persistInterruptedOverride(_ override: LocalTransferRecord, expectedRevision: UInt64) throws -> Bool {
        do { try update(id: override.id) { record in
            if (record.revision ?? 0) != expectedRevision { throw AdvancedOverride() }
            record.state = .interrupted
            record.summary = override.summary
            // A per-file backup error cannot explain away a separate failure
            // to read the card. Retry needs both pieces of evidence.
            record.failureReason = override.failureReason ?? record.failureReason
            record.results = override.results
            record.endedAt = override.endedAt
            record.expectedExclusionQueueQualification = nil
            record.pendingWithdrawalPaths = override.pendingWithdrawalPaths
            record.pendingReportPaths = override.pendingReportPaths
            record.reportStagingPaths = override.reportStagingPaths
            record.reportStagingPath = override.reportStagingPath
            record.relativeReportPaths = override.relativeReportPaths
            record.withdrawalReason = override.withdrawalReason
        }
        } catch is AdvancedOverride { return false }
        removeSettlementMarker(id: override.id)
        return true
    }

    public func recordPendingReportPaths(id: UUID, paths: [String], publicationID: UUID? = nil) throws {
        try update(id: id) { record in
            guard record.state == .running else { throw LocalTransferJournalError.invalidState }
            let staging = paths.filter { Self.isStagingName(URL(fileURLWithPath: $0).lastPathComponent, recordID: record.id) }
            record.reportStagingPaths = Array(Set((record.reportStagingPaths ?? []) + staging)).sorted()
            if let latest = staging.last { record.reportStagingPath = latest }
            let publicPaths = paths.filter { !staging.contains($0) }
            let allPaths = Array(Set((record.pendingReportPaths ?? []) + publicPaths)).sorted()
            record.pendingReportPaths = allPaths
            record.reportPublicationID = publicationID ?? record.reportPublicationID
            record.relativeReportPaths = Self.relativePaths(allPaths, record: record)
        }
    }

    /// Record staged bytes and their intended public paths atomically before publication.
    public func recordIntendedReportFacts(id: UUID, facts: [ReportFileFact], publicationID: UUID? = nil) throws {
        try update(id: id) { record in
            guard record.state == .running else { throw LocalTransferJournalError.invalidState }
            let paths = facts.map(\.path)
            let allPaths = Array(Set((record.pendingReportPaths ?? []) + paths)).sorted()
            record.pendingReportPaths = allPaths
            record.relativeReportPaths = Self.relativePaths(allPaths, record: record)
            record.reportPublicationID = publicationID ?? record.reportPublicationID
            // Keep every unpromoted generation: an earlier replacement may
            // already be public when its promotion failed.
            record.intendedReportFileFacts = (record.intendedReportFileFacts ?? []) + facts
        }
    }

    /// Promote recorded facts after confirming that staging directories are gone.
    public func promoteIntendedReportFacts(id: UUID, paths: [String], stagingPaths: [String] = []) throws {
        try update(id: id) { record in
            guard record.state == .running else { throw LocalTransferJournalError.invalidState }
            let intended = paths.compactMap { path in
                (record.intendedReportFileFacts ?? []).last { $0.path == path }
            }
            guard intended.count == paths.count, Set(intended.map(\.path)) == Set(paths) else { throw LocalTransferJournalError.invalidState }
            record.reportFileFacts = (record.reportFileFacts ?? []).filter { !paths.contains($0.path) } + intended
            record.intendedReportFileFacts = (record.intendedReportFileFacts ?? []).filter { !paths.contains($0.path) }
            // Only this publication's intent can identify its staging paths.
            // Older paths belong to recovery, even if they still exist.
            let staging = Array(Set(stagingPaths))
            let remaining = staging.filter { path in
                !(record.reportStagingPaths ?? []).contains(path)
                    || !Self.currentStagingIsAbsent(path, record: record)
            }
            guard remaining.isEmpty else {
                throw FileOperationError.unsafeOperation("Report staging cleanup could not be confirmed: " + remaining.joined(separator: ", "))
            }
            let retained = (record.reportStagingPaths ?? []).filter { !staging.contains($0) }
            record.reportStagingPaths = retained.isEmpty ? nil : retained
            record.reportStagingPath = retained.last
        }
    }

    /// Check the exact destination opened by this run, without following an
    /// older bookmark to a different mount or attempting recovery of old paths.
    static func currentStagingIsAbsent(_ path: String, record: LocalTransferRecord) -> Bool {
        let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
        let target = URL(fileURLWithPath: path).standardizedFileURL
        guard isStagingName(target.lastPathComponent, recordID: record.id) else { return false }
        let matches = roots.indices.filter {
            reportComparablePath(roots[$0].appendingPathComponent("Reports", isDirectory: true))
                == reportComparablePath(target.deletingLastPathComponent())
        }
        guard matches.count == 1, let index = matches.first, record.destinations.indices.contains(index) else { return false }
        let root = roots[index]
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let destination = record.destinations[index]
        if destination.volumeID != nil {
            guard (try? destination.validateIdentity(at: root)) != nil else { return false }
        }
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath()
        guard PathContainment.isStrictlyWithin(parent.path, root: resolvedRoot.path),
              (try? parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        var freshParent = parent
        freshParent.removeAllCachedResourceValues()
        if let volumeID = destination.volumeID {
            guard let values = try? freshParent.resourceValues(forKeys: LocalTransferResource.identityKeys),
                  LocalTransferResource.volumeIdentity(values) == volumeID else { return false }
        } else {
            // Without a volume identity, an owned public JSON on the contained
            // destination is the proof used by report recovery as well.
            let jsons = (record.pendingReportPaths ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
                .filter { $0.pathExtension == "json" && reportComparablePath($0.deletingLastPathComponent()) == reportComparablePath(parent) }
            guard jsons.contains(where: { isOwnedReportJSON($0, record: record) }) else { return false }
        }
        let resolvedTarget = parent.appendingPathComponent(target.lastPathComponent)
        var info = stat()
        return lstat(resolvedTarget.path, &info) != 0 && errno == ENOENT
    }

    deinit {
        if lockDescriptor >= 0 {
            flock(lockDescriptor, LOCK_UN)
            Darwin.close(lockDescriptor)
        }
    }

    @discardableResult
    public func enqueue(sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
                 cameraSettings: CameraLabelSettings, reportSettings: ReportPrefs, generateASCMHL: Bool = true,
                 projectID: UUID? = nil, projectCardID: UUID? = nil, estimatedSourceBytes: Int64? = nil,
                 retryingProject: LocalTransferRecord.ProjectRetry? = nil) throws -> UUID {
        try Self.checkDestinationList(destinationURLs)
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: sourceURL),
                                         destinations: try destinationURLs.map(LocalTransferResource.init(url:)),
                                         verificationMode: verificationMode, cameraSettings: cameraSettings, reportSettings: reportSettings,
                                         generateASCMHL: generateASCMHL, projectID: projectID, projectCardID: projectCardID,
                                         retryOf: retryingProject?.id)
        record.estimatedSourceBytes = estimatedSourceBytes.flatMap { $0 >= 0 ? $0 : nil }
        try insert(record, retryingProject: retryingProject)
        return record.id
    }

    /// Enqueues the exact folder identities prepared by the caller. Identity
    /// checks run while their access scopes are active, immediately before the
    /// durable record is committed; this never replaces them with fresh path
    /// lookups that could adopt a different folder at the same URL.
    @discardableResult
    public func enqueue(source: LocalTransferResource, destinations: [LocalTransferResource],
                        verificationMode: VerificationMode, cameraSettings: CameraLabelSettings,
                        reportSettings: ReportPrefs, generateASCMHL: Bool = true,
                        projectID: UUID? = nil, projectCardID: UUID? = nil,
                        estimatedSourceBytes: Int64? = nil,
                        retryingProject: LocalTransferRecord.ProjectRetry? = nil) throws -> UUID {
        try Self.checkDestinationList(destinations.map(\.url))
        let resources = [source] + destinations
        let scopedURLs = resources.map(\.url).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        try source.validateIdentity(at: source.url)
        for destination in destinations {
            try destination.validateIdentity(at: destination.url)
        }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: source,
                                         destinations: destinations,
                                         verificationMode: verificationMode, cameraSettings: cameraSettings,
                                         reportSettings: reportSettings, generateASCMHL: generateASCMHL,
                                         projectID: projectID, projectCardID: projectCardID, retryOf: retryingProject?.id)
        record.estimatedSourceBytes = estimatedSourceBytes.flatMap { $0 >= 0 ? $0 : nil }
        try insert(record, retryingProject: retryingProject)
        return record.id
    }

    private static var staleProjectRetry: FileOperationError {
        .unsafeOperation("This retry needs the original card and backup folders. Review the latest attempt in History or set up a new card with fresh backup folders.")
    }

    private func insert(_ record: LocalTransferRecord, retryingProject claim: LocalTransferRecord.ProjectRetry?) throws {
        try commit { history in
            var child = record
            if let claim {
                guard child.projectID == claim.jobID, child.projectCardID == claim.cardID else {
                    throw Self.staleProjectRetry
                }
                child.projectRetryRevision = claim.revision
                child.outputReservation = try Self.projectReservation(for: child, prior: history)
            } else if let job = child.projectID, let card = child.projectCardID,
                      history.contains(where: { $0.projectID == job && $0.projectCardID == card }) {
                // A stale setup cannot bypass the retry path by dropping its parent ID.
                throw Self.staleProjectRetry
            }
            return [child] + history
        }
    }

    /// Called under the journal lock both at enqueue and after asynchronous
    /// preflight. A missing reservation is valid only for a matching attempt
    /// that never acquired one. A mismatch must never fall back to mkdir.
    private static func projectReservation(for child: LocalTransferRecord,
                                           prior: [LocalTransferRecord]) throws -> OffloadFolderReservation? {
        guard let job = child.projectID, let card = child.projectCardID,
              let parent = prior.first(where: { $0.projectID == job && $0.projectCardID == card }),
              parent.id == child.retryOf, parent.id != child.id,
              let claim = parent.projectRetry(in: prior), claim.revision == child.projectRetryRevision,
              parent.source.namesSameFolder(as: child.source),
              parent.destinations.count == child.destinations.count,
              zip(parent.destinations, child.destinations).allSatisfy({ $0.namesSameFolder(as: $1) }) else {
            throw staleProjectRetry
        }
        let requested = SafetyValidator.destinationRootComponents(source: child.source.url, settings: child.cameraSettings)
        let frozen = parent.outputReservation?.components ??
            SafetyValidator.destinationRootComponents(source: parent.source.url, settings: parent.cameraSettings)
        func identical(_ left: [String], _ right: [String]) -> Bool {
            left.elementsEqual(right, by: { $0.utf8.elementsEqual($1.utf8) })
        }
        guard !frozen.isEmpty, identical(frozen, requested),
              identical(parent.cameraSettings.destinationPathComponents ?? frozen,
                        child.cameraSettings.destinationPathComponents ?? requested) else {
            throw staleProjectRetry
        }
        return parent.outputReservation
    }

    /// A retry is a new attempt, preserving the previous attempt and its evidence.
    @discardableResult
    public func requeue(id: UUID, generateASCMHL: Bool? = nil, recoverInNewFolders: Bool = false,
                        expectedResources: [LocalTransferResource]? = nil,
                        expectedRevision: UInt64? = nil) throws -> UUID {
        guard let original = records.first(where: { $0.id == id }), original.canRetry,
              original.state != .queued else { throw LocalTransferJournalError.invalidState }
        if let expectedRevision, (original.revision ?? 0) != expectedRevision {
            throw LocalTransferJournalError.invalidState
        }
        let resources = [original.source] + original.destinations
        if let expectedResources, !Self.matchesResourceSnapshot(resources, expectedResources) {
            throw LocalTransferJournalError.invalidState
        }
        // Check exactly the bookmarks the retry will inherit. A concurrent
        // reconnect must not validate one set and enqueue a different one.
        let access = try prepareToRun(record: original)
        defer { access.release() }
        var retry = LocalTransferRecord(id: UUID(), createdAt: Date(), source: original.source,
                                        destinations: original.destinations, verificationMode: original.verificationMode,
                                        cameraSettings: original.cameraSettings.reviewingAppleDoubles(on: access.sourceURL),
                                        reportSettings: original.reportSettings,
                                        generateASCMHL: generateASCMHL ?? original.generateASCMHL,
                                        projectID: original.projectID, projectCardID: original.projectCardID, retryOf: original.id)
        if recoverInNewFolders {
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            guard original.offersFreshRecovery, expectedRevision != nil else { throw LocalTransferJournalError.invalidState }
            try Self.validateRecovery(original, source: access.sourceURL, destinations: access.destinationURLs)
            retry.recoveryOperation = original.operationID
            #else
            throw LocalTransferJournalError.invalidState
            #endif
        } else {
            retry.outputReservation = original.outputReservation
        }
        retry.estimatedSourceBytes = original.estimatedSourceBytes
        try commit { records in
            guard let current = records.first(where: { $0.id == id }),
                  current.state == original.state, current.canRetry,
                  current.revision == original.revision,
                  Self.matchesResourceSnapshot([current.source] + current.destinations, resources) else {
                throw LocalTransferJournalError.invalidState
            }
            // Commit under the journal lock. UI checks alone cannot serialize
            // two windows that admitted the same recovery concurrently.
            guard !records.contains(where: { $0.retryOf == id && $0.state.showsInQueue
                && (recoverInNewFolders || $0.recoveryOperation != nil) }) else {
                throw LocalTransferJournalError.invalidState
            }
            return [retry] + records
        }
        return retry.id
    }

    public func prepareToRun(id: UUID) throws -> LocalTransferAccess {
        guard let record = records.first(where: { $0.id == id }), (record.state == .queued || record.canRetry) else {
            throw LocalTransferJournalError.invalidState
        }
        return try prepareToRun(record: record)
    }

    /// Uses the exact resource snapshot reserved by the caller. If the queued
    /// record changed while this request waited for its mount, reject it before
    /// resolving any bookmark or touching a filesystem.
    public func prepareToRun(id: UUID, expectedResources: [LocalTransferResource]) throws -> LocalTransferAccess {
        let record = try record(id: id, matching: expectedResources, requireRunnable: true)
        return try prepareToRun(record: record)
    }

    /// Queue editing indexes the original and resolved selections by URL.
    /// Refuse repeated keys before Edit, including two bookmarks that now
    /// resolve to one folder. Full filesystem preflight still runs on Start.
    private static func checkDestinationList(_ urls: [URL]) throws {
        guard !urls.isEmpty else { throw LocalTransferJournalError.missingDestinations }
        guard Set(urls).count == urls.count else {
            throw FileOperationError.unsafeOperation("Destination folders must be unique")
        }
    }

    private func prepareToRun(record: LocalTransferRecord) throws -> LocalTransferAccess {
        try Self.checkDestinationList(record.destinations.map(\.url))
        var scopedURLs: [URL] = []
        do {
            let resources = [record.source] + record.destinations
            var resolvedURLs: [URL] = []
            for resource in resources {
                try Task.checkCancellation()
                let resolved = try resource.resolve()
                if resolved.startAccessingSecurityScopedResource() { scopedURLs.append(resolved) }
                try resource.validateIdentity(at: resolved)
                resolvedURLs.append(resolved)
            }
            let destinations = Array(resolvedURLs.dropFirst())
            try Self.checkDestinationList(destinations)
            return LocalTransferAccess(sourceURL: resolvedURLs[0], destinationURLs: destinations, scopedURLs: scopedURLs)
        } catch {
            scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    /// Resolves and validates only the recorded source. Ejection must use
    /// this URL while retaining the returned security-scope lease; a saved
    /// path alone cannot prove that the same card is still mounted there.
    public func prepareSourceForEjection(id: UUID) throws -> LocalTransferAccess {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        return try prepareSourceForEjection(record: record)
    }

    /// Resolves only the source from the exact resource snapshot reserved by
    /// the caller, rejecting a changed record before filesystem access.
    public func prepareSourceForEjection(
        id: UUID,
        expectedResources: [LocalTransferResource]
    ) throws -> LocalTransferAccess {
        let record = try record(id: id, matching: expectedResources, requireRunnable: false)
        return try prepareSourceForEjection(record: record)
    }

    private func prepareSourceForEjection(record: LocalTransferRecord) throws -> LocalTransferAccess {
        var scopedURLs: [URL] = []
        do {
            let resolved = try record.source.resolve()
            if resolved.startAccessingSecurityScopedResource() { scopedURLs.append(resolved) }
            try record.source.validateIdentity(at: resolved)
            return LocalTransferAccess(sourceURL: resolved, destinationURLs: [], scopedURLs: scopedURLs)
        } catch {
            scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    /// Indexes into `[source] + destinations` whose stored access no longer
    /// resolves to the original folder (stale bookmark, unplugged drive).
    public func staleResourceIndexes(id: UUID) throws -> [Int] {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        return try staleResourceIndexes(record: record)
    }

    /// Checks and probes the exact resource snapshot reserved by the caller.
    /// A replaced queued record fails before bookmark resolution begins.
    public func staleResourceIndexes(
        id: UUID,
        expectedResources: [LocalTransferResource]
    ) throws -> [Int] {
        let snapshot = try record(id: id, matching: expectedResources, requireRunnable: false)
        let stale = try staleResourceIndexes(record: snapshot)
        // A slow probe must not label a replacement set of folders connected.
        _ = try record(id: id, matching: expectedResources, requireRunnable: false)
        return stale
    }

    private func staleResourceIndexes(record: LocalTransferRecord) throws -> [Int] {
        var stale: [Int] = []
        for (index, resource) in ([record.source] + record.destinations).enumerated() {
            try Task.checkCancellation()
            do {
                let resolved = try resource.resolve()
                let scoped = resolved.startAccessingSecurityScopedResource()
                defer { if scoped { resolved.stopAccessingSecurityScopedResource() } }
                try resource.validateIdentity(at: resolved)
            } catch {
                stale.append(index)
            }
        }
        return stale
    }

    /// Takes a journal snapshot under its lock and compares every resource
    /// token before any filesystem operation runs on that snapshot.
    private func record(
        id: UUID,
        matching expectedResources: [LocalTransferResource],
        requireRunnable: Bool
    ) throws -> LocalTransferRecord {
        try state.withLock { state in
            guard let record = state.records.first(where: { $0.id == id }),
                  !requireRunnable || record.state == .queued || record.canRetry,
                  Self.matchesResourceSnapshot([record.source] + record.destinations, expectedResources) else {
                throw LocalTransferJournalError.invalidState
            }
            return record
        }
    }

    private static func matchesResourceSnapshot(
        _ current: [LocalTransferResource],
        _ expected: [LocalTransferResource]
    ) -> Bool {
        guard current.count == expected.count else { return false }
        return zip(current, expected).allSatisfy { pair in
            let (current, expected) = pair
            return current.url == expected.url
                && current.bookmark == expected.bookmark
                && current.volumeID == expected.volumeID
                && current.resourceID == expected.resourceID
                && current.fileID == expected.fileID
                && current.creationDate == expected.creationDate
        }
    }

    /// Refreshes one stored location after access expired. The replacement must
    /// be the original volume and folder: anything else is rejected rather than
    /// silently substituted. Earlier attempts and their evidence are untouched.
    public func reauthorize(id: UUID, resourceIndex: Int, newURL: URL) throws {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        try reauthorize(snapshot: record, resourceIndex: resourceIndex, newURL: newURL)
    }

    /// The worker reserves the folders in this snapshot before it waits for drive access.
    public func reauthorize(snapshot record: LocalTransferRecord, resourceIndex: Int, newURL: URL) throws {
        let resources = [record.source] + record.destinations
        guard record.state == .queued || record.canRetry, resources.indices.contains(resourceIndex) else {
            throw LocalTransferJournalError.invalidState
        }
        // URL objects cache resource values: drop the cache so the identity reads
        // below observe the folder as it is now, not a deleted predecessor.
        var uncachedURL = newURL
        uncachedURL.removeAllCachedResourceValues()
        let refreshed = try LocalTransferResource(url: uncachedURL)
        try Self.validateReauthorization(original: resources[resourceIndex], recordCreatedAt: record.createdAt,
                                         refreshed: refreshed, refreshedURL: uncachedURL, name: newURL.lastPathComponent)
        // Bookmark creation can block while Start, a queue edit or report recovery
        // commits. Only change the requested folder on the latest matching record.
        try update(id: record.id) { current in
            guard current.createdAt == record.createdAt, current.state == record.state,
                  current.state == .queued || current.canRetry,
                  Self.matchesResourceSnapshot([current.source] + current.destinations, resources) else {
                throw LocalTransferJournalError.invalidState
            }
            if resourceIndex == 0 {
                current.source = refreshed
            } else {
                current.destinations[resourceIndex - 1] = refreshed
            }
        }
    }

    private static func validateReauthorization(original: LocalTransferResource, recordCreatedAt: Date,
                                         refreshed: LocalTransferResource, refreshedURL: URL, name: String) throws {
        // Reauthorization changes the access token, so a partial identity is
        // unsafe: it cannot establish both the original volume and folder.
        guard original.volumeID != nil, original.resourceID != nil,
              refreshed.volumeID != nil, refreshed.resourceID != nil else {
            throw LocalTransferJournalError.unverifiableIdentity(name: name)
        }
        let volumeOK = original.volumeID == refreshed.volumeID
        let resourceOK = original.folderMatches(refreshed: refreshed)
        // The folder's birth time is the third identity component, as in
        // validateIdentity: matching identifiers on a folder born at another
        // time name a recreated folder, not the original.
        let creationOK = original.creationDate == nil || original.creationDate == refreshed.creationDate
        guard volumeOK && resourceOK && creationOK else {
            throw LocalTransferJournalError.identityMismatch(name: name)
        }
        // Keep a readable, directory-only replacement in the journal. Without
        // this check a matching but inaccessible picker result would look
        // connected until the next queue attempt.
        try refreshed.validateIdentity(at: refreshedURL)
        // File identifiers may be reused once a folder is deleted, so a recreated
        // folder at the same path can present matching identifiers. The original
        // folder necessarily predates the transfer record; anything younger is a
        // replacement, not the original.
        if let birthtime = try? refreshedURL.resourceValues(forKeys: [.creationDateKey]).creationDate,
           birthtime > recordCreatedAt {
            throw LocalTransferJournalError.identityMismatch(name: name)
        }
    }

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    fileprivate struct PrefixHint: Codable, Sendable {
        let record: UUID
        let operation: UUID
        let fingerprint: String
        let ticket: PartialCheckpoint
    }

    fileprivate static func hints(_ record: LocalTransferRecord) -> [PrefixHint] {
        guard let bytes = record.prefixHints, bytes.count <= 512 * 1024,
              let entries = try? JSONDecoder().decode([PrefixHint].self, from: bytes),
              entries.count <= 16 else { return [] }
        guard let first = entries.first, first.fingerprint.utf8.count == 64,
              entries.allSatisfy({ $0.record == record.id && $0.operation == record.operationID
                  && $0.fingerprint == first.fingerprint }) else { return [] }
        return entries
    }

    private static func priorRoot(_ record: LocalTransferRecord, destinations: [URL]) throws -> PinnedDestinationDirectory {
        guard let reservation = record.outputReservation, let first = destinations.first,
              destinations.count == record.destinations.count else { throw LocalTransferJournalError.invalidState }
        for (resource, url) in zip(record.destinations, destinations) { try resource.validateIdentity(at: url) }
        let root = try PinnedDestinationDirectory.open(destination: first, rootComponents: reservation.components, createMissing: false)
        try reservation.verify(root, at: 0)
        return root
    }

    /// Run on the drive worker both at review and just before fresh reservation.
    /// Check names, identities and the incomplete marker before allocating any new folders.
    private static func validateRecovery(_ record: LocalTransferRecord, source: URL, destinations: [URL]) throws {
        try record.source.validateIdentity(at: source)
        let root = try PartialCheckpoint.blamingEarlierCopy { try priorRoot(record, destinations: destinations) }
        let card = try PinnedDestinationDirectory.open(destination: source, rootComponents: [], createMissing: false)
        let entries = hints(record)
        guard !entries.isEmpty else { throw LocalTransferJournalError.invalidState }
        for entry in entries {
            try Task.checkCancellation()
            let path = entry.ticket.path
            guard let parts = PathContainment.validatedRelativeComponents(path) else { throw LocalTransferJournalError.invalidState }
            // Never the writer's opener: it would create a missing folder on the card.
            let file = try card.openExistingRegularFile(at: path)
            let reader = try PartialCheckpoint.Reader(ticket: entry.ticket, root: root,
                sourceURL: card.destinationURL(for: path), source: VerifiedFileIdentity(file.snapshot()),
                path: path, components: parts)
            try reader.handle.close()
        }
    }

    /// Only the first backup provides prefixes. Retain at most one per active file,
    /// with a fixed ceiling even if a drive repeatedly fails during a long job.
    /// They change every 256 MiB, so they go to a small file of their own. The
    /// record in memory carries them into History only once the run settles.
    private func savePrefix(id: UUID, operation: UUID, path: String, ticket: PartialCheckpoint?, fingerprint: String) throws {
        try recoveryPoints.withLock { _ in
            let hints: Data? = try state.withLock { state in
                guard !state.loadFailed, let index = state.records.firstIndex(where: { $0.id == id }),
                      state.records[index].state == .running, state.records[index].operationID == operation else {
                    throw LocalTransferJournalError.invalidState
                }
                var entries = Self.hints(state.records[index]).filter { !$0.ticket.path.utf8.elementsEqual(path.utf8) }
                if let ticket {
                    entries.append(PrefixHint(record: id, operation: operation, fingerprint: fingerprint, ticket: ticket))
                }
                let hints = entries.isEmpty ? nil : try JSONEncoder().encode(Array(entries.suffix(16)))
                state.records[index].prefixHints = hints
                return hints
            }
            let points = Self.recoveryPointsURL(for: fileURL)
            if let hints {
                do {
                    try DurableJSONFile.write(
                        try JSONEncoder().encode(RecoveryPoints(record: id, operation: operation, hints: hints)),
                        to: points, what: "the recovery point", folder: "the history folder")
                } catch {
                    // An older set may name a file that has since finished.
                    try? Self.removeRecoveryPoints(points)
                    throw error
                }
            } else { try Self.removeRecoveryPoints(points) }
        }
    }

    /// Bind to the exact live operation. The callback runs once after source
    /// enumeration, before starting any copy workers. A failed write stops it.
    public func reviewingSource(_ settings: CameraLabelSettings, id: UUID, operationID: UUID,
                                savePrefixes: Bool = false) -> CameraLabelSettings {
        var bound = settings
        let snapshot = records
        if let run = snapshot.first(where: { $0.id == id }), run.operationID == operationID,
           run.state == .running, run.verificationMode == .standard, run.projectID == nil,
           run.projectCardID == nil, run.outputReservation != nil {
            if (savePrefixes && run.retryOf == nil) || run.recoveryOperation != nil {
                bound.savePrefix = { [weak self] path, ticket, fingerprint in
                    guard let self else { throw LocalTransferJournalError.invalidState }
                    try self.savePrefix(id: id, operation: operationID, path: path, ticket: ticket, fingerprint: fingerprint)
                }
            }
            if let prior = run.recoveryOperation {
                guard let parent = snapshot.first(where: { $0.id == run.retryOf }), parent.operationID == prior,
                      let destinations = run.runDestinationURLs, let source = run.runSourceURL,
                      let fingerprint = Self.hints(parent).first?.fingerprint else {
                    bound.reviewSource = { _ in throw LocalTransferJournalError.invalidState }
                    return bound
                }
                let entries = Self.hints(parent)
                bound.recoveryFingerprint = fingerprint
                bound.readPrefix = { path in
                    guard let hint = entries.first(where: { $0.ticket.path.utf8.elementsEqual(path.utf8) }) else { return nil }
                    try parent.source.validateIdentity(at: source)
                    return (hint.ticket, try PartialCheckpoint.blamingEarlierCopy {
                        try Self.priorRoot(parent, destinations: destinations)
                    })
                }
            }
        }
        bound.reviewSource = { [weak self] source in
            guard let self else { throw LocalTransferJournalError.invalidState }
            // An HDE clip announces no bytes, so the review would call it empty.
            let media = source.files.contains { $0.plannedStreamSize != nil } ? HDEVolume.concern
                : try SourceMediaReview(attempt: operationID, source: source).concern
            // A run with ASC MHL off reads the card's own record nowhere else.
            let concerns = try [media, ASCMHLGenerator.concernAboutCard(source)].compactMap { $0 }
            guard !concerns.isEmpty else {
                guard let current = self.records.first(where: { $0.id == id }),
                      current.state == .running, current.operationID == operationID else {
                    throw LocalTransferJournalError.invalidState
                }
                return current.sourceMediaConcern
            }
            let concern = concerns.joined(separator: " ")
            try self.recordCardConcern(concern, id: id, operationID: operationID)
            return concern
        }
        return bound
    }
    #endif

    /// Something about the card itself that no good copy can settle. It stays
    /// with this attempt and every retry of it.
    public func recordCardConcern(_ concern: String, id: UUID, operationID: UUID) throws {
        try update(id: id) { record in
            guard record.state == .running, record.operationID == operationID else {
                throw LocalTransferJournalError.invalidState
            }
            // A clip that differs from the card's own record is only seen in a
            // run that compares them, so an earlier concern must not hide it.
            if let known = record.sourceMediaConcern {
                if !known.contains(concern) { record.sourceMediaConcern = known + " " + concern }
            } else {
                record.sourceMediaConcern = concern
            }
            record.summary = record.sourceMediaConcern ?? concern
        }
    }

    public func markRunning(id: UUID, independentDestinationCount: Int? = nil,
                            sourceURL: URL? = nil, destinationURLs: [URL]? = nil,
                            sessionRecordIDs: Set<UUID> = [], operationID: UUID? = nil,
                            reserveOutputFolders: Bool = false, projectRetryID: UUID? = nil) throws {
        var checkedHints: Data?
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        // Opens and reads both drives, so it must not hold up History. The
        // commit below requires the very points that were checked here.
        let snapshot = records
        if let record = snapshot.first(where: { $0.id == id }), record.recoveryOperation != nil {
            guard let parent = snapshot.first(where: { $0.id == record.retryOf }) else {
                throw LocalTransferJournalError.invalidState
            }
            try Self.validateRecovery(parent, source: sourceURL ?? record.source.url,
                                      destinations: destinationURLs ?? record.destinations.map(\.url))
            checkedHints = parent.prefixHints
        }
        #endif
        var queueOutputs: [UUID: QueueOutputs] = [:]
        while true {
            // A drive that does not answer can hold this up for minutes, so
            // read the other cards' drives while History is not locked.
            let snapshot = records
            if !snapshot.contains(where: { $0.state == .running }), let record = snapshot.first(where: { $0.id == id }) {
                for other in Self.queueNeighbors(of: record, in: snapshot, sessionRecordIDs: sessionRecordIDs)
                where queueOutputs[other.id]?.revision != other.revision ?? 0 {
                    beforeQueueOutputLookup?()
                    queueOutputs[other.id] = Self.readQueueOutputs(of: other)
                }
                // Another card's record can name the same mount path. This card's
                // own name must be the last one set before its folder is chosen.
                if let name = record.source.displayName { VolumeRoute.adopt(name, for: sourceURL ?? record.source.url) }
            }
            do {
                return try markRunning(id: id, independentDestinationCount: independentDestinationCount,
                                       sourceURL: sourceURL, destinationURLs: destinationURLs,
                                       sessionRecordIDs: sessionRecordIDs, operationID: operationID,
                                       reserveOutputFolders: reserveOutputFolders, projectRetryID: projectRetryID,
                                       queueOutputs: queueOutputs, checkedHints: checkedHints)
            } catch is QueueOutputsOutdated {
                continue
            }
        }
    }

    private func markRunning(id: UUID, independentDestinationCount: Int?, sourceURL: URL?, destinationURLs: [URL]?,
                             sessionRecordIDs: Set<UUID>, operationID: UUID?, reserveOutputFolders: Bool,
                             projectRetryID: UUID?, queueOutputs: [UUID: QueueOutputs], checkedHints: Data?) throws {
        try commit { records in
            guard !records.contains(where: { $0.state == .running }) else { throw LocalTransferJournalError.invalidState }
            // Before anything is created: the queue may have changed meanwhile.
            if let record = records.first(where: { $0.id == id }) {
                let neighbors = Self.queueNeighbors(of: record, in: records, sessionRecordIDs: sessionRecordIDs)
                guard neighbors.allSatisfy({ queueOutputs[$0.id]?.revision == $0.revision ?? 0 }) else {
                    throw QueueOutputsOutdated()
                }
            }
            return try Self.updated(records, id: id) { record in
                guard (record.state == .queued || record.canRetry), (record.pendingWithdrawalPaths ?? []).isEmpty else { throw LocalTransferJournalError.invalidState }
                // Repeat identity checks after asynchronous preflight, against the exact
                // paths the executor will open. A bookmark may now point elsewhere.
                let source = sourceURL ?? record.source.url
                let destinations = destinationURLs ?? record.destinations.map(\.url)
                guard destinations.count == record.destinations.count else {
                    throw LocalTransferJournalError.invalidState
                }
                try record.source.validateIdentity(at: source)
                // The card was not read yet. A start that fails on a backup
                // says so, or no later retry could call the card safe.
                func explained(_ error: any Error) -> any Error {
                    reserveOutputFolders ? ResultFailureReason.explainingBackupFault(error, refusal: .backupRefused) : error
                }
                do {
                    for (resource, url) in zip(record.destinations, destinations) {
                        try resource.validateIdentity(at: url)
                    }
                } catch { throw explained(error) }
                if projectRetryID != nil || (record.projectID != nil && record.retryOf != nil) {
                    guard reserveOutputFolders, let job = record.projectID, let card = record.projectCardID,
                          let projectRetryID, projectRetryID == record.retryOf,
                          records.first(where: { $0.projectID == job && $0.projectCardID == card })?.id == id else {
                        throw Self.staleProjectRetry
                    }
                    let reservation = try Self.projectReservation(for: record, prior: records.filter { $0.id != id })
                    guard reservation?.directories == record.outputReservation?.directories else { throw Self.staleProjectRetry }
                    record.outputReservation = reservation
                }
                if let prior = record.recoveryOperation {
                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                    guard reserveOutputFolders, record.state == .queued, record.outputReservation == nil,
                          record.projectID == nil, record.projectCardID == nil, record.verificationMode == .standard,
                          let parent = records.first(where: { $0.id == record.retryOf }),
                          parent.operationID == prior, parent.offersFreshRecovery,
                          checkedHints != nil, parent.prefixHints == checkedHints else {
                        throw LocalTransferJournalError.invalidState
                    }
                    #else
                    throw LocalTransferJournalError.invalidState
                    #endif
                }
                do {
                    if reserveOutputFolders {
                        if let reservation = record.outputReservation {
                            guard reservation.directories.count == destinations.count else { throw LocalTransferJournalError.invalidState }
                            try SafetyValidator.validateResolvedDestinationRoots(source: source, destinations: destinations, settings: record.runCameraSettings)
                            for (index, destination) in destinations.enumerated() {
                                let pinned = try PinnedDestinationDirectory.open(destination: destination, rootComponents: reservation.components,
                                                                                createMissing: false)
                                try reservation.verify(pinned, at: index)
                            }
                        } else {
                            let requested = record
                            record.outputReservation = try OffloadFolderReservation.reserve(
                                source: source, destinations: destinations, settings: requested.cameraSettings, exact: requested.projectID != nil
                            ) { components in
                                var candidate = requested
                                candidate.outputReservation = OffloadFolderReservation(components: components, directories: [])
                                try SafetyValidator.validateResolvedDestinationRoots(source: source, destinations: destinations, settings: candidate.runCameraSettings)
                                try Self.validateQueueOutputs(record: candidate, source: source, destinations: destinations,
                                                              records: records, sessionRecordIDs: sessionRecordIDs, queueOutputs: queueOutputs)
                            }
                        }
                    }
                    try Self.validateQueueOutputs(record: record, source: source, destinations: destinations, records: records,
                                                  sessionRecordIDs: sessionRecordIDs, queueOutputs: queueOutputs)
                } catch { throw explained(error) }
                record.state = .running
                record.operationID = operationID
                record.prefixHints = nil
                record.reportPublicationID = nil
                record.reportFileFacts = nil
                record.intendedReportFileFacts = nil
                record.lastWithdrawnReportPaths = nil
                record.withdrawalReason = nil
                record.startedAt = Date()
                record.runSourceURL = source
                let manifestRoot = source.resolvingSymlinksKeepingCase()
                record.resolvedManifestRoot = manifestRoot.path == source.path ? nil : manifestRoot
                record.runDestinationURLs = destinations
                record.endedAt = nil
                record.summary = "Copying and verifying"
                record.independentDestinationCount = independentDestinationCount
                // A direct retry may reuse this record. Its earlier selected
                // plan is not evidence for the new attempt.
                record.pendingReportPaths = nil
                // Retain any unresolved older staging directory across a retry.
                record.relativeReportPaths = nil
                record.withdrawalReportsNotFound = nil
                record.projectCardSnapshot = nil
                record.plannedFileCounts = nil
                record.quickOnlyUnverified = nil
                record.expectedExclusionQueueQualification = nil
            }
        }
    }

    /// Save once, before results settle. Unknown counts in older records stay unknown.
    public func recordPlan(id: UUID, fileCounts: [Int], selectedSourceBytes: Int64? = nil) throws {
        try update(id: id) { record in
            guard record.state == .running, fileCounts.count == record.destinations.count,
                  fileCounts.allSatisfy({ $0 >= 0 }),
                  record.plannedFileCounts == nil || record.plannedFileCounts == fileCounts else {
                throw LocalTransferJournalError.invalidState
            }
            record.plannedFileCounts = fileCounts
            // Keep an existing queue estimate stable throughout this attempt.
            // A late scan correction must not rewind the whole queue bar.
            if record.estimatedSourceBytes == nil, let selectedSourceBytes, selectedSourceBytes >= 0 {
                record.estimatedSourceBytes = selectedSourceBytes
            }
        }
    }

    /// Where another card in the queue writes, read from its drives.
    private struct QueueOutputs {
        /// The record's revision when they were read.
        let revision: UInt64
        let paths: Result<[String], any Error>
    }

    /// A card was added or changed while the drives were being read.
    private struct QueueOutputsOutdated: Error {}

    /// The other cards whose output folders a start must stay clear of.
    private static func queueNeighbors(of record: LocalTransferRecord, in records: [LocalTransferRecord],
                                       sessionRecordIDs: Set<UUID>) -> [LocalTransferRecord] {
        records.filter { other in
            other.id != record.id && (other.state == .queued || other.state == .running
                || (sessionRecordIDs.contains(other.id) && other.startedAt != nil))
                // Rechecking the same original card is an intentional supported operation.
                && !record.source.namesSameFolder(as: other.source)
        }
    }

    /// Can block on a drive that does not answer. Never call it with History locked.
    private static func readQueueOutputs(of other: LocalTransferRecord) -> QueueOutputs {
        let urls = ([other.source] + other.destinations).map { (try? $0.resolve()) ?? $0.url }
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        return QueueOutputs(revision: other.revision ?? 0, paths: Result {
            try outputPaths(source: urls[0], destinations: Array(urls.dropFirst()), settings: other.runCameraSettings)
        })
    }

    private static func outputPaths(source: URL, destinations: [URL], settings: CameraLabelSettings) throws -> [String] {
        try destinations.map {
            let root = try SafetyValidator.resolvedDestinationRootChecked(source: source, destination: $0, settings: settings)
            // Portable names: also catch case-only collisions on exFAT/HFS+.
            return PathContainment.comparablePath(root.resolvingSymlinksInPath().path)
                .precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    private static func validateQueueOutputs(record: LocalTransferRecord, source: URL,
                                             destinations: [URL], records: [LocalTransferRecord],
                                             sessionRecordIDs: Set<UUID>, queueOutputs: [UUID: QueueOutputs]) throws {
        let outputs = try outputPaths(source: source, destinations: destinations, settings: record.runCameraSettings)
        for other in queueNeighbors(of: record, in: records, sessionRecordIDs: sessionRecordIDs) {
            guard let known = queueOutputs[other.id] else { throw QueueOutputsOutdated() }
            let otherOutputs = try known.paths.get()
            if outputs.contains(where: { a in otherOutputs.contains { b in
                // A fresh waiting card can choose its own suffix when it starts.
                if a == b && record.outputReservation != nil && other.state == .queued
                    && other.outputReservation == nil && other.projectID == nil { return false }
                return PathContainment.isWithin(a, root: b) || PathContainment.isWithin(b, root: a)
            } }) {
                throw FileOperationError.unsafeOperation(
                    "Two cards in this queue use the same or nested output folders. Change a card’s folder name or backup location before starting. Nothing was copied for this attempt."
                )
            }
        }
    }

    /// A queued card whose original source cannot be opened never ran. Keep
    /// that distinction durable instead of turning it into an interruption.
    public func fail(id: UUID, summary: String, reason: ResultFailureReason? = nil) throws {
        try update(id: id) { record in
            guard record.state == .queued || record.state == .running else {
                throw LocalTransferJournalError.invalidState
            }
            record.state = .failed
            record.summary = summary
            record.failureReason = reason?.rawValue
            record.endedAt = Date()
        }
    }

    public func removeQueued(id: UUID) throws {
        try commit { records in
            guard records.contains(where: { $0.id == id && $0.state == .queued }) else {
                throw LocalTransferJournalError.invalidState
            }
            return records.filter { $0.id != id }
        }
    }

    /// Replaces a waiting transfer's complete setup snapshot while preserving
    /// its identity and position in the queue. A running or finished record is
    /// immutable evidence and can never be edited through this path.
    public func replaceQueued(
        id: UUID,
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        cameraSettings: CameraLabelSettings,
        reportSettings: ReportPrefs,
        generateASCMHL: Bool,
        estimatedSourceBytes: Int64? = nil
    ) throws {
        try Self.checkDestinationList(destinationURLs)
        let source = try LocalTransferResource(url: sourceURL)
        let destinations = try destinationURLs.map(LocalTransferResource.init(url:))
        try commit { records in
            try Self.updated(records, id: id) { record in
                guard record.state == .queued, record.projectID == nil else {
                    throw LocalTransferJournalError.invalidState
                }
                record = LocalTransferRecord(
                    id: record.id,
                    createdAt: record.createdAt,
                    source: source,
                    destinations: destinations,
                    verificationMode: verificationMode,
                    cameraSettings: cameraSettings,
                    reportSettings: reportSettings,
                    generateASCMHL: generateASCMHL,
                    retryOf: source.namesSameFolder(as: record.source) ? record.retryOf : nil
                )
                record.estimatedSourceBytes = estimatedSourceBytes.flatMap { $0 >= 0 ? $0 : nil }
            }
        }
    }

    /// Replaces a queued setup with exact previously prepared identities.
    /// The selected folders are revalidated on this worker immediately before
    /// the journal update, so a same-path replacement fails closed.
    public func replaceQueued(
        id: UUID,
        source: LocalTransferResource,
        destinations: [LocalTransferResource],
        verificationMode: VerificationMode,
        cameraSettings: CameraLabelSettings,
        reportSettings: ReportPrefs,
        generateASCMHL: Bool,
        estimatedSourceBytes: Int64? = nil
    ) throws {
        try Self.checkDestinationList(destinations.map(\.url))
        let resources = [source] + destinations
        let scopedURLs = resources.map(\.url).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        try source.validateIdentity(at: source.url)
        for destination in destinations {
            try destination.validateIdentity(at: destination.url)
        }
        try commit { records in
            try Self.updated(records, id: id) { record in
                guard record.state == .queued, record.projectID == nil else {
                    throw LocalTransferJournalError.invalidState
                }
                record = LocalTransferRecord(
                    id: record.id,
                    createdAt: record.createdAt,
                    source: source,
                    destinations: destinations,
                    verificationMode: verificationMode,
                    cameraSettings: cameraSettings,
                    reportSettings: reportSettings,
                    generateASCMHL: generateASCMHL,
                    retryOf: source.namesSameFolder(as: record.source) ? record.retryOf : nil
                )
                record.estimatedSourceBytes = estimatedSourceBytes.flatMap { $0 >= 0 ? $0 : nil }
            }
        }
    }

    public func moveQueuedToTop(id: UUID) throws {
        try commit { records in
            guard let selected = records.first(where: { $0.id == id && $0.state == .queued }) else {
                throw LocalTransferJournalError.invalidState
            }
            return records.filter { $0.id != id } + [selected]
        }
    }

    /// Reorders the selected queued records without disturbing completed,
    /// running, project, or unrelated queued records. The input is run order;
    /// the journal stores newest first, so those records occupy their existing
    /// slots in reverse order.
    public func reorderQueued(idsInRunOrder orderedIDs: [UUID]) throws {
        try commit { records in
            let selectedIDs = Set(orderedIDs)
            guard selectedIDs.count == orderedIDs.count,
                  selectedIDs.allSatisfy({ id in
                      records.contains { $0.id == id && $0.state == .queued }
                  }) else {
                throw LocalTransferJournalError.invalidState
            }
            let recordsByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
            var replacements = orderedIDs.reversed().compactMap { recordsByID[$0] }.makeIterator()
            return records.map { record in
                selectedIDs.contains(record.id) ? (replacements.next() ?? record) : record
            }
        }
    }

    public func finish(
        id: UUID,
        results: [ResultRow],
        summary: String,
        hadIssues: Bool,
        quickOnlyUnverified: Bool? = nil,
        expectedExclusionQueueQualification: ExpectedExclusionQueueQualification? = nil,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        copyUSBLinkRate: UInt64? = nil,
        backupWrites: [BackupWriteMeasurement]? = nil,
        sourceFingerprint: String? = nil,
        skippedFinderMetadataPaths: [String]? = nil,
        projectCardSnapshot: Data? = nil,
        cleanupOnlyStagingPaths: [String] = [],
        pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []
    ) throws {
        try commit(settlementID: id) { records in try Self.updated(records, id: id) { record in
            guard record.state == .running else { throw LocalTransferJournalError.invalidState }
            record.results = results
            // The engine-proven set (`FileOperation.skippedFinderMetadataPaths`).
            // Status text alone never proves a skip.
            record.skippedFinderMetadataPaths = skippedFinderMetadataPaths
            record.copyDurationSeconds = performanceTelemetry?.copyDurationSeconds
                ?? copyDurationSeconds
                ?? record.copyDurationSeconds
            record.verifyDurationSeconds = performanceTelemetry?.verifyDurationSeconds
                ?? verifyDurationSeconds
                ?? record.verifyDurationSeconds
            if let performanceTelemetry {
                record.performanceTelemetry = performanceTelemetry
            } else if copyDurationSeconds != nil || verifyDurationSeconds != nil {
                record.performanceTelemetry = TransferPerformanceTelemetry(
                    copyDurationSeconds: record.copyDurationSeconds,
                    verifyDurationSeconds: record.verifyDurationSeconds
                )
            }
            record.sourceFingerprint = sourceFingerprint
            record.projectCardSnapshot = projectCardSnapshot
            record.quickOnlyUnverified = record.verificationMode == .quick ? quickOnlyUnverified : nil
            // A current transfer records the selected manifest size before
            // copying. A shorter or duplicated result set is incomplete even
            // if every retained row says it verified. A newly finishing attempt
            // without a saved plan is incomplete too; older decoded records
            // keep their historical state for provenance in History.
            let incompletePlan = !Self.hasCompletePlannedResults(record)
            // A complete plan can still contain copied-but-unverified rows.
            // Only Quick mode intentionally accepts that outcome.
            let missingVerification = record.verificationMode != .quick
                && results.allSatisfy { $0.isSuccessStatus || $0.isOmittedBySelection }
                && !TransferCompletion.verifiedEvidenceAgrees(results)
            // A skipped Finder view file is not an issue only while the one
            // predicate proves the record's skips; otherwise it is one. An
            // unproven list is an issue even when no skipped row remains, and
            // a record with no copied file is never complete.
            let skipsProven = Self.finderMetadataSkipsProven(record)
            record.state = record.sourceMediaConcern != nil || hadIssues || results.isEmpty || incompletePlan || missingVerification
                || !skipsProven || !results.contains(where: \.isSuccessStatus)
                || results.contains(where: { !$0.isSuccessStatus && !($0.isSkippedFinderMetadata && skipsProven) })
                ? .issues : .completed
            let truthfulSummary = incompletePlan
                ? "Transfer results are incomplete. Do not erase the card."
                : missingVerification && !hadIssues
                    ? "Some selected files were not verified. Do not erase the card."
                    : summary
            // A Quick-mode record must always say its contents were not
            // verified, whatever `summary` says. In the normal flow `summary`
            // already carries that note (see `TransferCompletion.verdict`),
            // so only add it once, never twice.
            if record.verificationMode == .quick {
                let note = TransferCompletion.quickModeNote
                record.summary = truthfulSummary.contains(note) ? truthfulSummary : "\(truthfulSummary) \(note)"
                record.state = .issues
            } else {
                record.summary = truthfulSummary
            }
            Self.setPendingWithdrawal(&record, reason: pendingWithdrawalReason, paths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
            if pendingWithdrawalReason == nil {
                let retained = cleanupOnlyStagingPaths.filter { (record.reportStagingPaths ?? []).contains($0) }
                record.cleanupOnlyStagingPaths = retained.isEmpty ? nil : Array(Set(retained)).sorted()
            }
            if pendingWithdrawalReason != nil { record.state = .issues; Self.appendPendingNote(&record) }
            record.endedAt = Date()
            // Simultaneous backups can run at the pace of the slowest one.
            // Keep only new, uninterrupted copies with measured work.
            if copyUSBLinkRate != nil || backupWrites != nil,
               record.state == .completed, record.retryOf == nil,
               let bytes = performanceTelemetry?.copyBytes, bytes > 0 {
                var remaining = bytes
                for row in results where !row.isSkippedFinderMetadata {
                    guard !row.wasReused, row.recopyOutcome == nil, (0...remaining).contains(row.size) else {
                        remaining = -1
                        break
                    }
                    remaining -= row.size
                }
                if remaining == 0, record.destinations.count == 1, let rate = copyUSBLinkRate,
                   DriveConnectionRegistryWalk.knownRates.contains(rate) {
                    record.copyUSBLinkRate = rate
                } else if remaining == 0, let writes = backupWrites, writes.count > 1,
                          writes.count == record.destinations.count, bytes % Int64(writes.count) == 0,
                          writes.allSatisfy({ $0.bytes == bytes / Int64(writes.count)
                              && $0.seconds.isFinite && $0.seconds > 0 }) {
                    record.backupWrites = writes
                }
            }
            if record.sourceMediaConcern != nil {
                record.quickOnlyUnverified = false
                record.projectCardSnapshot = nil
            }
            record.expectedExclusionQueueQualification = expectedExclusionQueueQualification
            if !Self.permitsExpectedExclusionQueueContinuation(record) {
                record.expectedExclusionQueueQualification = nil
            }
        } }
        removeSettlementMarker(id: id)
    }

    /// Recheck durable selected-file scope without opening old source media.
    /// Legacy, interrupted, cancelled and Quick records never qualify.
    public static func permitsExpectedExclusionQueueContinuation(_ record: LocalTransferRecord) -> Bool {
        guard record.sourceMediaConcern == nil, (record.pendingWithdrawalPaths ?? []).isEmpty,
              let qualification = record.expectedExclusionQueueQualification,
              TransferCompletion.verifiedEvidenceAgrees(record.results),
              record.state == .issues, record.verificationMode != .quick,
              record.startedAt != nil, record.endedAt != nil,
              record.sourceFingerprint?.isEmpty == false,
              let counts = record.plannedFileCounts else { return false }
        switch qualification {
        case .ordinaryTransfer:
            guard record.projectID == nil, record.projectCardID == nil else { return false }
        case .projectTransfer(let projectID, let cardID):
            guard record.projectID == projectID, record.projectCardID == cardID else { return false }
        }
        return TransferCompletion.exactExpectedExclusionRows(
            rows: record.results, source: rowSourceURL(record),
            destinations: record.resultDestinationURLs, settings: record.runCameraSettings,
            plannedFileCounts: counts,
            rootSource: record.runSourceURL ?? rowSourceURL(record),
            finderMetadataSkipsProven: finderMetadataSkipsProven(record)
        )
    }

    /// `TransferCompletion.finderMetadataSkipsProven` for a saved record.
    ///
    /// A record keeps no source manifest, so the manifest handed to the
    /// predicate is rebuilt from the record's own rows (every row's source
    /// path), and only after the saved plan is covered exactly
    /// (`hasCompletePlannedResults`: each backup's selected rows match
    /// `plannedFileCounts`, recorded before copying from the manifest with
    /// skipped files left out). Otherwise the manifest is nil and any skip is
    /// unproven. For a persisted record, rule 4 (every proven path is on the
    /// card's manifest) is therefore tautological: the record-level guarantee
    /// is its rows, its planned counts and the card fingerprint, with every
    /// other rule of the predicate (proven list, one row per backup at its
    /// own place, no stray skipped row) still applied. A record with no
    /// skipped row and no proven list has nothing to prove.
    ///
    /// The saved run source names backup roots; the row source supplies the
    /// lexical spelling of the card paths, including for a symlinked selection.
    public static func finderMetadataSkipsProven(_ record: LocalTransferRecord) -> Bool {
        // Nothing to prove: no rebuilt manifest, no file-system work.
        guard record.skippedFinderMetadataPaths?.isEmpty == false else {
            return !record.results.contains(where: \.isSkippedFinderMetadata)
        }
        let manifest: [URL]? = hasCompletePlannedResults(record)
            ? Set(record.results.map(\.path)).map { URL(fileURLWithPath: $0, isDirectory: false) }
            : nil
        return TransferCompletion.finderMetadataSkipsProven(
            rows: record.results, provenPaths: record.skippedFinderMetadataPaths, sourceFiles: manifest,
            destinations: record.resultDestinationURLs, source: record.runSourceURL ?? rowSourceURL(record),
            settings: record.runCameraSettings, savedRowSource: rowSourceURL(record)
        )
    }

    /// The card folder the run read, found from the rows at the proven
    /// paths: the one folder that holds every row and has a row at each
    /// proven path (skipped, or failed by the final gate). Falls back to
    /// the recorded run source when no single folder fits.
    private static func rowSourceURL(_ record: LocalTransferRecord) -> URL {
        let proven = (record.skippedFinderMetadataPaths ?? []) + (record.cameraSettings.excludedAppleDoublePaths ?? [])
        let fallback = record.runSourceURL ?? record.source.url
        guard let first = proven.first else { return fallback }
        let candidateRows = record.results.filter {
            $0.isSkippedFinderMetadata || (!$0.isSuccessStatus && FinderMetadataSelection.isFinderName(($0.path as NSString).lastPathComponent))
                || ResultOutcome(statusText: $0.status) == .excludedAppleDouble
        }
        // Every possible root must have a row for the first proven path.
        // Compare the recorded bytes so a leading mark cannot absorb the slash
        // and a canonically equivalent filename cannot stand in for this one.
        let suffix = Data(("/" + first).utf8)
        let rowPaths = Set(candidateRows.map { Data($0.path.utf8) })
        let candidates = rowPaths.compactMap { path -> String? in
            guard path.count > suffix.count, path.suffix(suffix.count) == suffix else { return nil }
            return String(decoding: path.dropLast(suffix.count), as: UTF8.self)
        }
        let fitting = candidates.filter { folder in
            proven.allSatisfy { rowPaths.contains(Data((folder + "/" + $0).utf8)) }
                && record.results.allSatisfy { PathContainment.isStrictlyWithin($0.path, root: folder) }
        }
        guard fitting.count == 1, let folder = fitting.first else { return fallback }
        return URL(fileURLWithPath: folder, isDirectory: true)
    }

    /// Rows at a proven path that the final gate failed (the file stopped
    /// being a Finder view file mid-run). Skipped at Start, they were never
    /// in the saved plan.
    private static func isFailedProvenSkip(_ row: ResultRow, source: URL, proven: Set<Data>) -> Bool {
        guard !row.isSuccessStatus, !row.isOmittedBySelection,
              let relative = PathContainment.relativePath(row.path, under: source.path),
              PathContainment.validatedRelativeComponents(relative)?.last.map(FinderMetadataSelection.isFinderName) == true else { return false }
        return proven.contains(Data(relative.utf8))
    }

    /// Most recent proof that this exact manifest completed with verified
    /// rows. Quick, incomplete, failed, and legacy records never match.
    public func matchingVerifiedRecord(sourceFingerprint: String) -> LocalTransferRecord? {
        records
            .filter {
                $0.sourceFingerprint == sourceFingerprint
                    && $0.state == .completed
                    && $0.verificationMode != .quick
                    && Self.hasCompleteVerifiedResults($0)
                    && $0.endedAt != nil
            }
            .max { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }
    }

    /// Every row verified, except skipped Finder view files, which count only
    /// while `finderMetadataSkipsProven(record)` holds; the per-backup and
    /// planned-count checks apply to the other rows.
    private static func hasCompleteVerifiedResults(_ record: LocalTransferRecord) -> Bool {
        record.results.allSatisfy { $0.isVerifiedStatus || $0.isSkippedFinderMetadata }
            && TransferCompletion.verifiedEvidenceAgrees(record.results)
            && hasCompletePlannedResults(record)
            && finderMetadataSkipsProven(record)
    }

    /// Match the recorded selected-file count for each destination. Reviewed
    /// AppleDouble exclusions and entries BitMatch does not copy are retained
    /// as evidence but are not selected files, so they do not make a complete
    /// selected-file plan look short or long.
    /// Rows that were selected at Start, excluding a skip later failed by the gate.
    public static func plannedRows(_ record: LocalTransferRecord) -> [ResultRow] {
        let proven = Set((record.skippedFinderMetadataPaths ?? []).map { Data($0.utf8) })
        let source = rowSourceURL(record)
        return record.results.filter {
            $0.isInSelectedPlan && !(!proven.isEmpty && isFailedProvenSkip($0, source: source, proven: proven))
        }
    }

    /// Partition the selected rows exactly once. Counting the matches in
    /// aggregate allowed a row under two roots to hide an unassigned row.
    /// Distinct source files must also identify distinct output files.
    /// Use lexical paths so checking a journal never reopens a card.
    public static func hasCompletePlannedResults(_ record: LocalTransferRecord) -> Bool {
        let roots = record.resultDestinationURLs.map { PathContainment.comparableComponents($0.path) }
        guard let plan = record.plannedFileCounts, !plan.isEmpty,
              plan.count == record.destinations.count, plan.count == roots.count,
              Set(roots).count == roots.count else { return false }
        var sources = Array(repeating: Set<String>(), count: plan.count)
        var outputs = Set<String>()
        for row in plannedRows(record) {
            guard let path = row.destinationPath, path.hasPrefix("/"), !row.path.isEmpty else { return false }
            let parts = PathContainment.comparableComponents(path)
            var owner: Int?
            for index in roots.indices where parts.count > roots[index].count && parts.starts(with: roots[index]) {
                guard owner == nil else { return false }
                owner = index
            }
            guard let index = owner,
                  outputs.insert(parts.dropFirst().joined(separator: "/")).inserted,
                  sources[index].insert(row.path).inserted else { return false }
        }
        return zip(plan, sources).allSatisfy { count, paths in
            paths.count == count && paths == sources[0]
        }
    }

    /// A provisional report was written before settlement, but replacing it
    /// with the final report failed after the journal finish succeeded.
    public func recordReportPublicationFailure(id: UUID, summary: String, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        try update(id: id) { record in
            guard record.state == .completed || record.state == .issues else { throw LocalTransferJournalError.invalidState }
            record.state = .issues
            Self.setPendingWithdrawal(&record, reason: pendingWithdrawalReason, paths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
            record.summary = summary
            Self.appendPendingNote(&record)
            record.quickOnlyUnverified = false
            record.expectedExclusionQueueQualification = nil
        }
        removeSettlementMarker(id: id)
    }

    public func interrupt(id: UUID, summary: String, results: [ResultRow]? = nil, reason: ResultFailureReason? = nil, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        try update(id: id) { record in
            guard record.state == .running else { throw LocalTransferJournalError.invalidState }
            record.state = .interrupted
            Self.setPendingWithdrawal(&record, reason: pendingWithdrawalReason, paths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
            record.expectedExclusionQueueQualification = nil
            record.summary = summary
            Self.appendPendingNote(&record)
            if let reason { record.failureReason = reason.rawValue }
            if let results { record.results = results }
            record.endedAt = Date()
        }
        removeSettlementMarker(id: id)
    }

    public func cancel(id: UUID, summary: String = "Cancelled", results: [ResultRow]? = nil, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        try update(id: id) { record in
            // A late or repeated cancellation must not replace the evidence a retry inherits.
            guard record.state == .queued || record.state == .running else {
                throw LocalTransferJournalError.invalidState
            }
            record.state = .cancelled
            Self.setPendingWithdrawal(&record, reason: pendingWithdrawalReason, paths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
            record.expectedExclusionQueueQualification = nil
            record.summary = summary
            Self.appendPendingNote(&record)
            if let results { record.results = results }
            record.endedAt = Date()
        }
        removeSettlementMarker(id: id)
    }

    private func removeSettlementMarker(id: UUID) {
        let marker = fileURL.deletingLastPathComponent().appendingPathComponent(".\(fileURL.lastPathComponent).settling-\(id.uuidString)")
        let witness = fileURL.deletingLastPathComponent().appendingPathComponent(".\(fileURL.lastPathComponent).settling-witness-\(id.uuidString)")
        do { try beforeSettlementMarkerRemoval?() } catch { return }
        try? FileManager.default.removeItem(at: witness)
        if (try? FileManager.default.removeItem(at: marker)) != nil {
            try? DurableJSONFile.flushDirectory(fileURL.deletingLastPathComponent(), folder: "the history folder")
        }
    }

    private static func setPendingWithdrawal(_ record: inout LocalTransferRecord, reason: String?, paths: [String]?, removedStagingPaths: [String]) {
        let remaining = (record.reportStagingPaths ?? []).filter { !removedStagingPaths.contains($0) }
        record.reportStagingPaths = remaining.isEmpty ? nil : remaining
        record.reportStagingPath = remaining.last
        let cleanupOnly = (record.cleanupOnlyStagingPaths ?? []).filter { remaining.contains($0) }
        record.cleanupOnlyStagingPaths = cleanupOnly.isEmpty ? nil : cleanupOnly
        guard let reason else { return }
        let paths = Array(Set((paths ?? record.pendingReportPaths ?? []) + (record.reportStagingPaths ?? [])))
            .filter { !removedStagingPaths.contains($0) }.sorted()
        guard !paths.isEmpty else { return }
        let allPaths = Array(Set((record.pendingReportPaths ?? []) + paths.filter { !isStagingName(URL(fileURLWithPath: $0).lastPathComponent, recordID: record.id) })).sorted()
        record.pendingReportPaths = allPaths
        record.relativeReportPaths = relativePaths(allPaths, record: record)
        record.pendingWithdrawalPaths = paths
        record.withdrawalReason = reason
    }

    private static func appendPendingNote(_ record: inout LocalTransferRecord) {
        guard let paths = record.pendingWithdrawalPaths, !paths.isEmpty else { return }
        record.summary = record.summary.components(separatedBy: " Reports on an unavailable backup").first ?? record.summary
        record.summary += pendingNote + " Pending: " + paths.joined(separator: ", ") + ". " + (record.withdrawalReason ?? "Withdrawal could not be confirmed.")
    }

    private func update(id: UUID, mutation: (inout LocalTransferRecord) throws -> Void) throws {
        try commit { records in try Self.updated(records, id: id, mutation: mutation) }
    }

    private static func updated(_ records: [LocalTransferRecord], id: UUID,
                                mutation: (inout LocalTransferRecord) throws -> Void) throws -> [LocalTransferRecord] {
        var updated = records
        guard let index = updated.firstIndex(where: { $0.id == id }) else { throw LocalTransferJournalError.invalidState }
        let revision = updated[index].revision ?? 0
        try mutation(&updated[index])
        if let concern = updated[index].sourceMediaConcern, !updated[index].summary.contains(concern) {
            updated[index].summary += " " + concern
        }
        updated[index].revision = revision &+ 1
        return updated
    }

    /// Computes the new records from the current ones and writes them, all
    /// under the lock, so no two changes interleave. Records change only
    /// after the write succeeds.
    private func commit(settlementID: UUID? = nil, _ change: ([LocalTransferRecord]) throws -> [LocalTransferRecord]) throws {
        try state.withLock { state in
            guard !state.loadFailed else { throw LocalTransferJournalError.unreadableJournal(state.persistenceError ?? "Unknown error") }
            let updated = try change(state.records)
            do {
                if let settlementID, let record = updated.first(where: { $0.id == settlementID }) {
                    let marker = fileURL.deletingLastPathComponent().appendingPathComponent(".\(fileURL.lastPathComponent).settling-\(settlementID.uuidString)")
                    try DurableJSONFile.write(try JSONEncoder().encode(Self.settlementMarker(for: record)), to: marker,
                                              what: "the settlement marker", folder: "the history folder")
                    try Self.persist(updated, to: fileURL, afterRename: afterJournalRename)
                    // Keep a durable writing-phase witness while the flushed
                    // stamp is installed: its own rename may land before its
                    // directory flush fails, and rollback can fail too.
                    let witness = fileURL.deletingLastPathComponent().appendingPathComponent(".\(fileURL.lastPathComponent).settling-witness-\(settlementID.uuidString)")
                    try DurableJSONFile.write(try JSONEncoder().encode(Self.settlementMarker(for: record)), to: witness,
                                              what: "the settlement witness", folder: "the history folder")
                    do {
                        try DurableJSONFile.write(try JSONEncoder().encode(Self.settlementMarker(for: record, phase: .flushed)), to: marker,
                                                  what: "the settlement marker", folder: "the history folder", afterRename: afterFlushedMarkerRename)
                        try FileManager.default.removeItem(at: witness)
                    } catch {
                        // A re-stamp can itself fail after rename. Restore the
                        // conservative phase before propagating the failure.
                        try? DurableJSONFile.write(try JSONEncoder().encode(Self.settlementMarker(for: record)), to: marker,
                                                   what: "the settlement marker", folder: "the history folder")
                        throw error
                    }
                } else {
                    try Self.persist(updated, to: fileURL, afterRename: afterJournalRename)
                }
                state.records = updated
                state.persistenceError = nil
            } catch let failure as FlushAfterPublishFailure {
                // A terminal verdict must not be published until its directory
                // flush succeeds, even if its rename already reached disk.
                if settlementID == nil { state.records = updated }
                state.persistenceError = failure.localizedDescription
                throw failure
            } catch {
                state.persistenceError = error.localizedDescription
                throw error
            }
        }
    }

    private static func persist(_ updated: [LocalTransferRecord], to fileURL: URL,
                                afterRename: (@Sendable () throws -> Void)? = nil) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // A running attempt's recovery points live only in their own file. A
        // copy here could outlive the point being cleared.
        var saved = updated
        for index in saved.indices where saved[index].state == .running { saved[index].prefixHints = nil }
        try DurableJSONFile.write(try encoder.encode(saved), to: fileURL,
                                  what: "the journal", folder: "the history folder", afterRename: afterRename)
    }
}
