#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation

/// A read-only snapshot. It cannot become transfer evidence, a retry plan,
/// a live card check, or permission to erase/eject. Never persisted.
public enum CardCoverage {
    public struct Difference: Sendable, Equatable {
        public enum Reason: String, Sendable {
            case unrecorded = "Not in this transfer"
            case excluded = "Excluded from the last transfer"
            case sourceChanged = "Source differs from the record"
            case missing = "No regular file at the backup path"
            case changed = "Backup differs from the record"
            case unreadable = "Couldn’t check this file"
            case unsupported = "Unsupported source item"
            case emptyRecording = "Empty recording on source"
            case noLongerOnSource = "Recorded file absent from source"
        }
        public let path: String
        public let reason: Reason
    }

    public struct Backup: Sendable {
        public enum Status: Sendable, Equatable {
            case checked, partial, unavailable, insufficientRecord, changedDuringCheck
        }
        public let index: Int
        public let status: Status
        public let matched: Int
        public let differences: [Difference]

        static func skipped(_ index: Int, _ status: Status) -> Self {
            Self(index: index, status: status, matched: 0, differences: [])
        }
    }

    /// Directory or disk evidence is advisory. Different volume IDs do not
    /// establish separate hardware, particularly on iOS or composite storage.
    public struct Storage: Sendable, Equatable {
        public let onSourceDrive: [Int]
        public let sharingAnotherBackup: [Int]
        public let separationUnknown: Bool

        struct Location {
            let volume: String?
            let disk: String?
            func sharesStorage(with other: Location) -> Bool {
                (volume != nil && volume == other.volume) || (disk != nil && disk == other.disk)
            }
        }

        static func assess(source: Location, folders: [Int: Location], hasUncheckedFolders: Bool = false) -> Self {
            let indexes = folders.keys.sorted()
            var sameSource = [Int]()
            var sameBackup = [Int]()
            var unknown = hasUncheckedFolders
            for index in indexes {
                guard let folder = folders[index] else { continue }
                if folder.sharesStorage(with: source) {
                    sameSource.append(index)
                } else if folder.disk == nil || source.disk == nil {
                    unknown = true
                }
                // A shared backup group is worth calling out even when a
                // different group is also on the source drive.
                // Keep both endpoints when only one can be tied to the
                // source. Omitting it can make two unrelated folders look
                // like a pair if the disk lookup was incomplete.
                if folders.contains(where: { otherIndex, other in
                    otherIndex != index && folder.sharesStorage(with: other)
                        && !(folder.sharesStorage(with: source) && other.sharesStorage(with: source))
                }) {
                    sameBackup.append(index)
                }
            }
            return Self(onSourceDrive: sameSource, sharingAnotherBackup: sameBackup, separationUnknown: unknown)
        }
    }

    public struct Progress: Sendable {
        public enum Stage: Sendable, Equatable {
            case inventory, source, backup(Int), confirming
        }
        public let stage: Stage
        public let fraction: Double?
        public let unrecordedCount: Int
    }

    /// Count the planned bytes once per pass. Charge skipped files to the
    /// *work* budget only, never to the matched count. No timer or rescan.
    private struct Meter {
        let budget: Double
        let added: Int
        let report: @Sendable (Progress) -> Void
        private var completed = 0.0
        private var lastFraction = -1.0
        private var lastStage: Progress.Stage?
        private var lastTime = ContinuousClock.now

        init(plan: BackupRecoveryPlan, copies: Int, added: Int, report: @escaping @Sendable (Progress) -> Void) {
            // One extra unit per entry keeps a pass of empty files measurable.
            budget = (Double(plan.totalBytes) + Double(plan.files.count)) * Double(1 + copies)
            self.added = added
            self.report = report
        }

        mutating func advance(_ units: Double, stage: Progress.Stage) {
            completed += units
            let fraction = min(0.999, completed / max(1, budget))
            let now = ContinuousClock.now
            guard stage != lastStage || fraction - lastFraction >= 0.002 || lastTime.duration(to: now) >= .seconds(1)
            else { return }
            report(Progress(stage: stage, fraction: fraction, unrecordedCount: added))
            lastFraction = fraction
            lastStage = stage
            lastTime = now
        }

        mutating func read(_ file: RecordedBackupFile, from root: PinnedDestinationDirectory,
                           at path: String, expected: VerifiedFileIdentity, stage: Progress.Stage,
                           check: () throws -> Void) throws -> VerifiedFileIdentity {
            var remaining = Double(file.size) + 1
            advance(0, stage: stage)
            do {
                let stamp = try file.read(from: root, at: path, expected: expected, consume: { chunk in
                    try check()
                    remaining -= Double(chunk.count)
                    advance(Double(chunk.count), stage: stage)
                })
                advance(remaining, stage: stage)
                return stamp
            } catch is CancellationError {
                // A stopped check didn't finish the rest of this clip.
                throw CancellationError()
            } catch {
                advance(remaining, stage: stage)
                throw error
            }
        }
    }

    public struct Snapshot: Sendable {
        public let checkedAt: Date
        /// Nil when no complete record was available for comparison.
        public let sourceCount: Int?
        public let sourceDifferences: [Difference]
        public let backups: [Backup]
        /// Remaining regular source files with no confirmed copy among the
        /// folders actually checked. Nil if no comparison could be trusted.
        public let withoutMatch: [String]?
        public let storage: Storage?
        public let skippedFinderFiles: Int
        public let inventoryOnly: Bool

        /// The union of several incomplete folders may cover the card even
        /// when none holds an intact copy of the entire selection.
        public var completeFolderCount: Int {
            guard let sourceCount, sourceCount > 0, sourceDifferences.isEmpty, withoutMatch?.isEmpty == true else { return 0 }
            return backups.filter {
                $0.status == .checked && $0.matched == sourceCount && $0.differences.isEmpty
            }.count
        }
    }

    /// History is newest first. Never look through a newer failure, Quick
    /// run, or pending attempt to find an older, more encouraging result.
    public static func latest(for source: LocalTransferResource, in records: [LocalTransferRecord]) -> LocalTransferRecord? {
        guard canRecognize(source) else { return nil }
        return records.first { $0.source.namesSameFolder(as: source) }
    }

    public static func canRecognize(_ source: LocalTransferResource) -> Bool {
        guard let volume = source.volumeID, UUID(uuidString: volume) != nil,
              source.creationDate != nil, source.resourceID != nil else { return false }
        return source.namesSameFolder(as: source)
    }

    /// The existing journal plan validates evidence and maps camera paths
    /// to their actual (including project/roll) locations on each backup.
    private struct Destination {
        let plan: BackupRecoveryPlan
        let access: LocalTransferReadAccess
        let root: PinnedDestinationDirectory
        var verified: [(String, VerifiedFileIdentity)] = []
        var differences: [Difference] = []

        func finish(sourceHasIssues: Bool, check: () throws -> Void) throws -> Backup {
            do {
                for (path, stamp) in verified {
                    try check()
                    guard try root.currentRegularFileIdentity(at: path) == stamp else {
                        return .skipped(plan.index, .changedDuringCheck)
                    }
                }
                try plan.resource.validateIdentity(at: access.url)
                guard root.logicalRootStillMatchesPinnedDirectory() else {
                    return .skipped(plan.index, .changedDuringCheck)
                }
                let partial = sourceHasIssues || verified.count + differences.count != plan.files.count
                return Backup(index: plan.index, status: partial ? .partial : .checked,
                              matched: verified.count, differences: differences)
            } catch is CancellationError { throw CancellationError() }
            catch { return .skipped(plan.index, .unavailable) }
        }
    }

    /// Never mount a missing volume, follow a moved bookmark to another
    /// folder or materialize provider files just because a card was selected.
    private static func localAccess(_ resource: LocalTransferResource) throws -> LocalTransferReadAccess {
        guard let id = resource.volumeID, UUID(uuidString: id) != nil,
              !BackupTargetPolicy.isCloudManagedPath(resource.url.path) else { throw BackupRecoveryError.storage }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting, .withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url = try URL(resolvingBookmarkData: resource.bookmark, options: options,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        // Bookmark resolution expands Darwin's /var and /tmp aliases.
        // Keep exact spelling for each component after alias expansion.
        guard !stale, url.isFileURL, PathContainment.comparableComponents(url.path).elementsEqual(
            PathContainment.comparableComponents(resource.url.path), by: { $0.utf8.elementsEqual($1.utf8) }
        ) else {
            throw BackupRecoveryError.storage
        }
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let info = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
            guard info.volumeIsLocal == true, info.isUbiquitousItem != true,
                  !BackupTargetPolicy.isCloudManagedPath(url.resolvingSymlinksInPath().path) else {
                throw BackupRecoveryError.storage
            }
            try resource.validateIdentity(at: url)
            return LocalTransferReadAccess(url: url, scoped: scoped)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private static func inventory(_ scan: CardSource.SourceEnumeration) throws -> [Data: VerifiedFileIdentity] {
        var files = [Data: VerifiedFileIdentity]()
        for item in scan.files {
            guard let identity = item.identity, identity.inode != 0,
                  files.updateValue(identity, forKey: Data(item.relativePath.utf8)) == nil
            else { throw BackupRecoveryError.evidence }
        }
        return files
    }

    // Only classify otherwise unrecorded files. A saved, ordinary file
    // named .DS_Store must still match its original SHA-256.
    private static func isFinderFile(_ entry: FileEntry, card: PinnedDestinationDirectory,
                                     check: @Sendable () throws -> Void) throws -> Bool {
        guard FinderMetadataSelection.isFinderName(entry.url.lastPathComponent) else { return false }
        do {
            let file = try card.openExistingRegularFile(at: entry.relativePath)
            let info = try file.snapshot()
            guard VerifiedFileIdentity(info) == entry.identity else { return false }
            let handle = try file.readingHandle()
            defer { try? handle.close() }
            let finder = try FinderMetadataSelection.isFinderFile(
                named: entry.url.lastPathComponent, fd: handle.fileDescriptor, size: entry.size, checkCancellation: check)
            return finder && file.nameStillMatchesPinnedFile(info)
        } catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    /// Blocking. Use a bounded drive worker. One source pass irrespective
    /// of backup count. Each successful read must match the *recorded*
    /// SHA-256, including when both drives now hold identical changed bytes.
    public static func inspect(
        source: LocalTransferResource, record: LocalTransferRecord,
        checkCancellation check: @Sendable () throws -> Void = { try Task.checkCancellation() },
        storageProvider: any PhysicalDiskIdentityProviding = SystemPhysicalDiskIdentityProvider(),
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) throws -> Snapshot {
        try check()
        guard latest(for: source, in: [record]) != nil, !record.hasPendingReportRecovery,
              record.state == .completed || record.state == .issues,
              record.verificationMode != .quick, !record.destinations.isEmpty else {
            throw BackupRecoveryError.evidence
        }
        progress(Progress(stage: .inventory, fraction: nil, unrecordedCount: 0))
        let access = try localAccess(source)
        defer { access.release() }
        try record.source.validateIdentity(at: access.url)
        let card = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
        var reference: BackupRecoveryPlan?
        var active: [Destination] = []
        defer { for item in active { item.access.release() } }
        var backups: [Backup] = []
        for index in record.destinations.indices {
            try check()
            let plan: BackupRecoveryPlan
            do { plan = try BackupRecoveryPlan(record: record, index: index) }
            catch is CancellationError { throw CancellationError() }
            catch {
                backups.append(.skipped(index, .insufficientRecord))
                continue
            }
            if let baseline = reference?.files, !plan.files.elementsEqual(baseline, by: {
                $0.path.utf8.elementsEqual($1.path.utf8) && $0.sha256 == $1.sha256 && $0.size == $1.size
            }) {
                backups.append(.skipped(index, .insufficientRecord))
                continue
            }
            if reference == nil { reference = plan }
            try check()
            do {
                let drive = try localAccess(plan.resource)
                do {
                    guard SafetyValidator.folderOverlap(access.url, drive.url) == nil else {
                        throw BackupRecoveryError.storage
                    }
                    let root = try PinnedDestinationDirectory.open(destination: drive.url, rootComponents: [], createMissing: false)
                    active.append(Destination(plan: plan, access: drive, root: root))
                } catch { drive.release(); throw error }
            } catch { backups.append(.skipped(index, .unavailable)) }
        }
        try check()
        guard let reference else {
            return Snapshot(checkedAt: Date(), sourceCount: nil, sourceDifferences: [], backups: backups,
                            withoutMatch: nil, storage: nil, skippedFinderFiles: 0, inventoryOnly: false)
        }
        let baseline = reference.files
        let scan = try CardSource.enumerateSource(base: access.url, checkCancellation: check)
        let initial = try inventory(scan)
        let recorded = Set(baseline.map { Data($0.path.utf8) })
        var issues = scan.unsupported.map { Difference(path: $0.relativePath, reason: .unsupported) }
        let reviewedExclusions = Set((record.cameraSettings.excludedAppleDoublePaths ?? []).map { Data($0.utf8) })
            .subtracting((record.skippedFinderMetadataPaths ?? []).map { Data($0.utf8) })
        var finderFiles = Set<Data>()
        var empty = Set<Data>()
        var added = 0
        let onCard = Set(scan.files.map { Data($0.relativePath.utf8) })
        func hasItsFile(_ path: String) -> Bool {
            guard let file = FinderMetadataSelection.path(besideCompanion: path).map({ Data($0.utf8) }) else { return true }
            return onCard.contains(file) && !recorded.contains(file)
        }
        for item in scan.files {
            try check()
            let key = Data(item.relativePath.utf8)
            if SourceMediaInspection.inspect(relativePath: item.relativePath, kind: .regularFile,
                                             size: .logicalBytes(item.size)) == .emptyMedia {
                empty.insert(key)
                issues.append(.init(path: item.relativePath, reason: .emptyRecording))
            } else if !recorded.contains(key) {
                if reviewedExclusions.contains(key) {
                    issues.append(.init(path: item.relativePath, reason: .excluded))
                } else if record.cameraSettings.skipFinderViewFiles, hasItsFile(item.relativePath), try isFinderFile(item, card: card, check: check) {
                    finderFiles.insert(key)
                } else {
                    issues.append(.init(path: item.relativePath, reason: .unrecorded))
                    added += 1
                }
            }
        }

        // With no backups connected, report inventory differences immediately.
        // Don't read a card full of footage to compare it with nothing.
        var meter = Meter(plan: reference, copies: active.count, added: added, report: progress)
        var eligible = Set<Data>()
        for file in baseline {
            try check()
            let key = Data(file.path.utf8)
            guard let stamp = initial[key] else {
                issues.append(.init(path: file.path, reason: .noLongerOnSource))
                if !active.isEmpty { meter.advance(Double(file.size) + 1, stage: .source) }
                continue
            }
            if stamp.size != file.size || empty.contains(key) || active.isEmpty {
                if stamp.size != file.size && !empty.contains(key) {
                    issues.append(.init(path: file.path, reason: .sourceChanged))
                }
                if !active.isEmpty { meter.advance(Double(file.size) + 1, stage: .source) }
                continue
            }
            do {
                _ = try meter.read(file, from: card, at: file.path, expected: stamp, stage: .source, check: check)
                eligible.insert(key)
            } catch is CancellationError { throw CancellationError() }
            catch BackupRecoveryError.changed, BackupRecoveryError.touched { issues.append(.init(path: file.path, reason: .sourceChanged)) }
            catch { issues.append(.init(path: file.path, reason: .unreadable)) }
        }

        for i in active.indices {
            let drive = active[i]
            let stage = Progress.Stage.backup(drive.plan.index)
            for file in drive.plan.files {
                try check()
                var attemptedRead = false
                defer { if !attemptedRead { meter.advance(Double(file.size) + 1, stage: stage) } }
                guard eligible.contains(Data(file.path.utf8)) else { continue }
                do {
                    guard let stamp = try drive.root.currentRegularFileIdentity(at: file.backupPath) else {
                        active[i].differences.append(.init(path: file.path, reason: .missing))
                        continue
                    }
                    guard !CardSource.isDatalessFile(drive.access.url.appendingPathComponent(file.backupPath)) else {
                        active[i].differences.append(.init(path: file.path, reason: .unreadable))
                        continue
                    }
                    attemptedRead = true
                    let identity = try meter.read(file, from: drive.root, at: file.backupPath,
                                                  expected: stamp, stage: stage, check: check)
                    active[i].verified.append((file.backupPath, identity))
                } catch is CancellationError { throw CancellationError() }
                catch BackupRecoveryError.changed, BackupRecoveryError.touched { active[i].differences.append(.init(path: file.path, reason: .changed)) }
                catch { active[i].differences.append(.init(path: file.path, reason: .unreadable)) }
            }
        }
        try check()
        progress(Progress(stage: .confirming, fraction: nil, unrecordedCount: added))
        // Resolve storage through the opened scopes, off the UI thread.
        // A disconnected or invalidated folder never contributes to a group.
        let sourceDisk = active.isEmpty ? nil : storageProvider.physicalDiskIdentity(for: access.url)
        // Finish *all* potentially slow disk lookups before re-stamping
        // any folder. The first backup may change while probing the last.
        var storage = [Int: Storage.Location]()
        for drive in active {
            try check()
            let disk = storageProvider.physicalDiskIdentity(for: drive.access.url)
            storage[drive.plan.index] = .init(volume: drive.plan.resource.volumeID, disk: disk)
        }
        // A source walk can take minutes. Defer the final backup identity
        // checks until after it. These reads are a snapshot, never a lock.
        let final = try CardSource.enumerateSource(base: access.url, checkCancellation: check)
        guard try inventory(final) == initial, Set(final.unsupported) == Set(scan.unsupported),
              card.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
        for drive in active {
            try check()
            let result = try drive.finish(sourceHasIssues: !issues.isEmpty, check: check)
            if result.status != .checked && result.status != .partial {
                storage.removeValue(forKey: drive.plan.index)
            }
            backups.append(result)
        }
        // Take the intersection of gaps, never the sum of matches.
        // Two drives can match the very same file and both miss another.
        var gaps: Set<Data>?
        for backup in backups where backup.status == .checked || backup.status == .partial {
            var missed = Set<Data>()
            for difference in backup.differences {
                try check()
                missed.insert(Data(difference.path.utf8))
            }
            if gaps == nil { gaps = missed } else { gaps?.formIntersection(missed) }
            if gaps?.isEmpty == true { break }
        }
        let withoutMatch = try gaps.map { missed in
            try scan.files.compactMap { entry -> String? in
                try check()
                let key = Data(entry.relativePath.utf8)
                if finderFiles.contains(key) { return nil }
                return !eligible.contains(key) || missed.contains(key) ? entry.relativePath : nil
            }
        }
        guard card.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
        try record.source.validateIdentity(at: access.url)
        try check()
        let assessment = storage.isEmpty ? nil : Storage.assess(
            source: .init(volume: source.volumeID, disk: sourceDisk), folders: storage,
            hasUncheckedFolders: storage.count != backups.count)
        return Snapshot(checkedAt: Date(), sourceCount: scan.files.count - finderFiles.count, sourceDifferences: issues,
                        backups: backups.sorted { $0.index < $1.index }, withoutMatch: withoutMatch,
                        storage: assessment, skippedFinderFiles: finderFiles.count, inventoryOnly: active.isEmpty)
    }
}
#endif
