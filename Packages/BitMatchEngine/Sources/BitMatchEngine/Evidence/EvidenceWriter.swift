// EvidenceWriter.swift - Writes a transfer's CSV, JSON and checksum evidence.
import Darwin
import Foundation
import CryptoKit


private struct ReportPublicationCollision: LocalizedError {
    let path: String
    var errorDescription: String? { "a file appeared at \(path)" }
}

/// Pins report identity and bytes before a path-based operation. The final
/// lstat and re-hash close before unlink or rename, including on SMB. Darwin
/// has no conditional rename/unlink by identity: another process can still
/// replace the path between the final check and the path-based operation.
final class PinnedReportFile {
    struct IdentityChanged: LocalizedError {
        let path: String
        var errorDescription: String? { "A file at \(path) changed and was left in place." }
    }
    struct ActionFailed: LocalizedError {
        let path: String
        let action: String
        let underlying: Error
        var errorDescription: String? { "A file at \(path) could not be \(action) and was left in place: \(underlying.localizedDescription)" }
    }
    private let url: URL
    private let identity: stat
    private let didOpen: (Int32) -> Void
    let sha256: String
    var size: UInt64 { UInt64(identity.st_size) }
    var modificationDate: Date { Date(timeIntervalSince1970: Double(identity.st_mtimespec.tv_sec) + Double(identity.st_mtimespec.tv_nsec) / 1_000_000_000) }

    init(url: URL, didOpen: @escaping (Int32) -> Void = { _ in }) throws {
        let snapshot = try Self.read(url, didOpen: didOpen)
        self.url = url
        self.didOpen = didOpen
        self.identity = snapshot.0
        self.sha256 = snapshot.1
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec &&
        (b.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    }

    static func readContents(_ url: URL, maximumSize: Int? = nil) throws -> Data {
        try read(url, didOpen: { _ in }, captureContents: true, maximumSize: maximumSize).2
    }

    private static func read(_ url: URL, didOpen: (Int32) -> Void, captureContents: Bool = false, maximumSize: Int? = nil) throws -> (stat, String, Data) {
        var pathInfo = stat()
        guard lstat(url.path, &pathInfo) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), pathInfo.st_size >= 0 else {
            throw FileOperationError.unsafeOperation("Report is not a regular file at \(url.path)")
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        didOpen(fd)
        defer { _ = close(fd) }
        var initial = stat()
        guard fstat(fd, &initial) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (initial.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), initial.st_size >= 0 else {
            throw FileOperationError.unsafeOperation("Report is not a regular file at \(url.path)")
        }
        guard same(pathInfo, initial) else { throw IdentityChanged(path: url.path) }
        if let maximumSize, initial.st_size > maximumSize {
            throw FileOperationError.unsafeOperation("Report exceeds the allowed size at \(url.path)")
        }
        var hash = SHA256()
        var contents = Data()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress!, bytes.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if count == 0 { break }
            let chunk = Data(buffer.prefix(count))
            hash.update(data: chunk)
            if captureContents {
                if let maximumSize, count > maximumSize - contents.count {
                    throw FileOperationError.unsafeOperation("Report exceeds the allowed size at \(url.path)")
                }
                contents.append(chunk)
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard same(initial, after) else { throw IdentityChanged(path: url.path) }
        return (initial, hash.finalize().map { String(format: "%02x", $0) }.joined(), contents)
    }

    func requireUnchanged() throws {
        var current = stat()
        guard lstat(url.path, &current) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (current.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw FileOperationError.unsafeOperation("Report is not a regular file at \(url.path)")
        }
        guard Self.same(identity, current) else { throw IdentityChanged(path: url.path) }
        let verified = try Self.read(url, didOpen: didOpen)
        guard Self.same(identity, verified.0), sha256 == verified.1 else { throw IdentityChanged(path: url.path) }
        guard lstat(url.path, &current) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard Self.same(identity, current) else { throw IdentityChanged(path: url.path) }
    }

    func remove(beforeAction: () throws -> Void = {}) throws {
        try requireUnchanged()
        do {
            try beforeAction()
            guard unlink(url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        } catch { throw ActionFailed(path: url.path, action: "removed", underlying: error) }
    }

    func rename(to destination: URL, beforeAction: () throws -> Void = {}) throws {
        try requireUnchanged()
        do {
            try beforeAction()
            guard renameatx_np(AT_FDCWD, url.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch { throw ActionFailed(path: url.path, action: "withdrawn", underlying: error) }
    }

    /// Publish to an exclusive file claim when a FAT or SMB volume refuses
    /// exclusive rename. Keep the staged original as recovery proof until publication settles.
    func publish(to destination: URL) throws {
        do {
            try rename(to: destination)
        } catch let error as ActionFailed {
            guard permitsExclusiveCopy(after: error) else { throw error }
            try copyExclusively(to: destination)
        }
    }

    private func permitsExclusiveCopy(after error: ActionFailed) -> Bool {
        let underlying = error.underlying as NSError
        guard underlying.domain == NSPOSIXErrorDomain else { return false }
        var filesystem = statfs()
        guard statfs(url.path, &filesystem) == 0 else { return false }
        let type = withUnsafeBytes(of: filesystem.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return Self.permitsExclusiveCopy(code: Int32(underlying.code), fileSystem: type)
    }

    /// rename(2): ENOTSUP means the file system does not support the flag, and
    /// EINVAL that it does not know it. A report is a plain file that stays in
    /// its folder, so EINVAL's other causes cannot apply. The copy creates its
    /// name with O_EXCL, so it never replaces a file either.
    static func permitsExclusiveCopy(code: Int32, fileSystem: String) -> Bool {
        [ENOTSUP, EOPNOTSUPP, EINVAL].contains(code)
            && DirectPublicationFilesystems.exclusiveRenameMayBeRefused.contains(fileSystem.lowercased())
    }

    /// Move a pinned report to a unique hidden name without replacing an occupant.
    /// Return the actual name so recovery never has to guess which suffix won.
    func withdraw(recordID: UUID) throws -> URL {
        for suffix in 0..<64 {
            try Task.checkCancellation()
            let destination = url.deletingLastPathComponent().appendingPathComponent(
                ReportName.withdrawnName(report: url.lastPathComponent, recordID: recordID, collision: suffix))
            do {
                try rename(to: destination)
                return destination
            } catch let error as ActionFailed {
                let underlying = error.underlying as NSError
                if permitsExclusiveCopy(after: error) {
                    do {
                        try copyExclusively(to: destination)
                        let hidden = try PinnedReportFile(url: destination)
                        guard hidden.size == size, hidden.sha256 == sha256 else {
                            throw IdentityChanged(path: destination.path)
                        }
                        try remove(beforeAction: { try hidden.requireUnchanged() })
                        return destination
                    } catch let collision as NSError where collision.domain == NSPOSIXErrorDomain && collision.code == Int(EEXIST) {
                        continue
                    } catch {
                        throw ActionFailed(path: url.path, action: "withdrawn", underlying: error)
                    }
                }
                guard underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EEXIST) else { throw error }
            }
        }
        throw ActionFailed(path: url.path, action: "withdrawn", underlying:
            FileOperationError.unsafeOperation("No free hidden report name was found"))
    }

    /// Write only through the descriptor created by O_EXCL. A competing
    /// destination, including a symlink, is never opened for writing.
    func copyExclusively(to destination: URL) throws {
        try requireUnchanged()
        let source = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(source) }
        var sourceInfo = stat()
        guard fstat(source, &sourceInfo) == 0, Self.same(identity, sourceInfo) else {
            throw IdentityChanged(path: url.path)
        }
        let target = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard target >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(target) }
        var writtenHash = SHA256()
        do {
            try writeCopy(from: source, to: target, at: destination, writtenHash: &writtenHash)
        } catch {
            // Clean up only the still-named file we opened exclusively. If it
            // changed, keep the staged proof and let recovery report it.
            do {
                var owned = stat()
                guard fstat(target, &owned) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                let partial = try PinnedReportFile(url: destination)
                let expected = writtenHash.finalize().map { String(format: "%02x", $0) }.joined()
                guard Self.same(owned, partial.identity), partial.sha256 == expected else {
                    throw IdentityChanged(path: destination.path)
                }
                try partial.remove()
            } catch {
                throw ReportExportError.unsettledReports(error.localizedDescription, [destination.path])
            }
            throw error
        }
    }

    private func writeCopy(from source: Int32, to target: Int32, at destination: URL, writtenHash: inout SHA256) throws {
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = Darwin.read(source, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { bytes in
                    Darwin.write(target, bytes.baseAddress!.advanced(by: offset), count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard written > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                writtenHash.update(data: Data(buffer[offset..<(offset + written)]))
                offset += written
            }
        }
        try DurableJSONFile.flushToDrive(target, what: "the report")
        try requireUnchanged()
        let copy = try PinnedReportFile(url: destination)
        var owned = stat()
        guard fstat(target, &owned) == 0, Self.same(owned, copy.identity),
              copy.size == size, copy.sha256 == sha256 else {
            throw IdentityChanged(path: destination.path)
        }
    }

    func replace(with source: URL, beforeAction: () throws -> Void = {}) throws {
        try requireUnchanged()
        do {
            try beforeAction()
            guard Darwin.rename(source.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        } catch { throw ActionFailed(path: url.path, action: "replaced", underlying: error) }
    }
}

// MARK: - Export Outcome

/// Thrown when the requested automatic report cannot be saved. Carried into the
/// completion message, the journal record, and the queue decision so verified
/// media is never confused with a failed requested report.
public enum ReportExportError: LocalizedError, Sendable {
    case noSaveLocation
    case missingChecksum(String)
    case replacementFilesChanged
    case cleanupFailed(String)
    case unsettledReports(String, [String])
    public var pendingWithdrawalPaths: [String] {
        if case .unsettledReports(_, let paths) = self { return paths }
        return []
    }
    public var errorDescription: String? {
        switch self {
        case .noSaveLocation: "Cannot find a valid directory to save reports"
        case .missingChecksum(let path): "No recorded checksum for \(path)."
        case .replacementFilesChanged: "The replacement report does not match the recorded report files."
        case .cleanupFailed(let details): "Report cleanup failed: \(details)"
        case .unsettledReports(let details, _): "Reports are unsettled and will be withdrawn: \(details)"
        }
    }
}

public struct TransferSelectionEvidence: Codable, Sendable {
    public let policy: String
    /// Partial exports may not contain every source file; counts describe retained rows.
    public let countsBasis: String
    public let sourceFileCount: Int
    public let selectedFileCount: Int
    public let excludedFileCount: Int
    /// Distinct skipped Finder files; absent from older reports and when none were skipped.
    public let skippedFinderViewFileCount: Int?
    public let excludedSourcePaths: [String]

    public init(results: [ResultRow], excludedFromFileCounts: Set<UUID> = []) {
        let all = Set(results.map(\.path))
        let excluded = Set(results.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.map(\.path))
        // A skipped Finder view file is not selected either, but it is not
        // "excluded": that word is reserved for AppleDouble.
        let skipped = Set(results.filter(\.isSkippedFinderMetadata).map(\.path))
        policy = "exclude-appledouble-companions"
        countsBasis = "recorded-source-results"
        sourceFileCount = all.count
        selectedFileCount = Set(results.filter { $0.isInSelectedPlan && !excludedFromFileCounts.contains($0.id) }.map(\.path)).count
        excludedFileCount = excluded.count
        skippedFinderViewFileCount = skipped.isEmpty ? nil : skipped.count
        excludedSourcePaths = excluded.sorted()
    }
}

// MARK: - Enhanced JSON Report Structures
/// Identifies the report PDF, including its byte digest.
public struct ReportPDFEvidence: Codable, Sendable {
    public let filename: String
    public let sha256: String
    public init(filename: String, sha256: String) {
        self.filename = filename
        self.sha256 = sha256
    }
}

/// `Project` is the optional project section (`photographyJob`); the app
/// supplies its own type, and the engine only encodes it.
public struct EnhancedJSONReport<Project: Codable & Sendable>: Codable, Sendable {
    // Version 3.0 adds the optional photographyJob object. When it is nil,
    // every pre-existing report field retains its 2.0 meaning. Version 3.1
    // records the terminal safety verdict and optional PDF publication evidence.
    public let reportVersion: String
    public let timestamp: Date
    public let jobId: UUID
    public let mode: String
    public let source: SourceInfo
    public let destinations: [DestinationInfo]
    
    // Enhanced statistics
    public let statistics: Statistics
    public let extensions: [String: Int]  // File extension breakdown
    public let performance: Performance
    public let verification: Verification
    public let results: [JSONReportItem]
    public let photographyJob: Project?
    public var operatorName: String? = nil
    public var notes: String? = nil
    public let safeToErase: Bool?
    public let pdfEvidence: ReportPDFEvidence?
    /// Explicit scope, present only when source files were deliberately omitted.
    public var selection: TransferSelectionEvidence? = nil
    
    public struct SourceInfo: Codable, Sendable {
        public let path: String
        public let name: String
        public let totalSize: Int64
        public let fileCount: Int
        public let cameraDetected: String?
        public let driveType: String  // "NVMe", "SSD", "HDD", "Network"

        public init(path: String, name: String, totalSize: Int64, fileCount: Int, cameraDetected: String?, driveType: String) {
            self.path = path
            self.name = name
            self.totalSize = totalSize
            self.fileCount = fileCount
            self.cameraDetected = cameraDetected
            self.driveType = driveType
        }
    }
    
    public struct DestinationInfo: Codable, Sendable {
        public let path: String
        public let name: String
        public let availableSpace: Int64
        public let driveType: String
        /// Not measured per backup; nil rather than a guess (Promise 3).
        public let copyDuration: TimeInterval?
        public let verifyDuration: TimeInterval?

        public init(path: String, name: String, availableSpace: Int64, driveType: String, copyDuration: TimeInterval?, verifyDuration: TimeInterval?) {
            self.path = path
            self.name = name
            self.availableSpace = availableSpace
            self.driveType = driveType
            self.copyDuration = copyDuration
            self.verifyDuration = verifyDuration
        }
    }
    
    public struct Statistics: Codable, Sendable {
        public let totalFiles: Int
        public let totalBytes: Int64
        public let matches: Int
        public let issues: Int
        public var excluded: Int? = nil
        /// Distinct skipped Finder view files (`.DS_Store`); nil when none,
        /// so a report without skips keeps its earlier keys.
        public var skippedFinderViewFiles: Int? = nil
        public let successRate: Double
        public let averageFileSize: Int64
        public let largestFile: FileInfo?
        public let smallestFile: FileInfo?

        public init(totalFiles: Int, totalBytes: Int64, matches: Int, issues: Int, successRate: Double, averageFileSize: Int64, largestFile: FileInfo?, smallestFile: FileInfo?, excluded: Int? = nil, skippedFinderViewFiles: Int? = nil) {
            self.totalFiles = totalFiles
            self.totalBytes = totalBytes
            self.matches = matches
            self.issues = issues
            self.excluded = excluded
            self.skippedFinderViewFiles = skippedFinderViewFiles
            self.successRate = successRate
            self.averageFileSize = averageFileSize
            self.largestFile = largestFile
            self.smallestFile = smallestFile
        }
    }
    
    public struct FileInfo: Codable, Sendable {
        public let path: String
        public let size: Int64

        public init(path: String, size: Int64) {
            self.path = path
            self.size = size
        }
    }
    
    public struct Performance: Codable, Sendable {
        public let totalDuration: TimeInterval
        public let copyDurationSeconds: TimeInterval?
        public let verifyDurationSeconds: TimeInterval?
        public let overlapDurationSeconds: TimeInterval?
        public let copyBytes: Int64?
        public let verifyBytes: Int64?
        public let mhlDurationSeconds: TimeInterval?
        public let mhlBytes: Int64?
        public let destinationRereadsAvoided: Int?
        public let sourceRereadsAvoided: Int?
        public let throughputMBps: Double
        public let peakSpeedMBps: Double?
        public let averageSpeedMBps: Double
        public let filesPerSecond: Double
        public let workers: Int?
        public let verifyWorkers: Int?
        /// Verify lanes the run used (one per backup drive while verifying
        /// during the copy). Nil in records from before lanes existed.
        public let verifyLanes: Int?
        public let bottleneck: String?  // "Source Read", "Destination Write", "CPU", "Network"

        public init(
            totalDuration: TimeInterval,
            copyDurationSeconds: TimeInterval?,
            verifyDurationSeconds: TimeInterval?,
            overlapDurationSeconds: TimeInterval? = nil,
            copyBytes: Int64? = nil,
            verifyBytes: Int64? = nil,
            mhlDurationSeconds: TimeInterval? = nil,
            mhlBytes: Int64? = nil,
            destinationRereadsAvoided: Int? = nil,
            sourceRereadsAvoided: Int? = nil,
            throughputMBps: Double,
            peakSpeedMBps: Double?,
            averageSpeedMBps: Double,
            filesPerSecond: Double,
            workers: Int?,
            verifyWorkers: Int? = nil,
            verifyLanes: Int? = nil,
            bottleneck: String?
        ) {
            self.totalDuration = totalDuration
            self.copyDurationSeconds = copyDurationSeconds
            self.verifyDurationSeconds = verifyDurationSeconds
            self.overlapDurationSeconds = overlapDurationSeconds
            self.copyBytes = copyBytes
            self.verifyBytes = verifyBytes
            self.mhlDurationSeconds = mhlDurationSeconds
            self.mhlBytes = mhlBytes
            self.destinationRereadsAvoided = destinationRereadsAvoided
            self.sourceRereadsAvoided = sourceRereadsAvoided
            self.throughputMBps = throughputMBps
            self.peakSpeedMBps = peakSpeedMBps
            self.averageSpeedMBps = averageSpeedMBps
            self.filesPerSecond = filesPerSecond
            self.workers = workers
            self.verifyWorkers = verifyWorkers
            self.verifyLanes = verifyLanes
            self.bottleneck = bottleneck
        }
    }
    
    public struct Verification: Codable, Sendable {
        public let method: String
        public let algorithm: String?
        public let issuesByType: [String: Int]
        public let checksumCache: CacheStats?
        /// New reports record the selected plan separately from saved results.
        /// Older reports omit this field; method/algorithm alone do not prove
        /// that a card reread or a complete transfer happened.
        public let scope: VerificationScopeEvidence?

        public init(method: String, algorithm: String?, issuesByType: [String: Int], checksumCache: CacheStats?, scope: VerificationScopeEvidence? = nil) {
            self.method = method
            self.algorithm = algorithm
            self.issuesByType = issuesByType
            self.checksumCache = checksumCache
            self.scope = scope
        }
    }
    
    public struct CacheStats: Codable, Sendable {
        public let hits: Int
        public let misses: Int
        public let hitRate: Double

        public init(hits: Int, misses: Int, hitRate: Double) {
            self.hits = hits
            self.misses = misses
            self.hitRate = hitRate
        }
    }

    public init(reportVersion: String, timestamp: Date, jobId: UUID, mode: String, source: SourceInfo, destinations: [DestinationInfo], statistics: Statistics, extensions: [String: Int], performance: Performance, verification: Verification, results: [JSONReportItem], photographyJob: Project?, notes: String? = nil, safeToErase: Bool? = nil, pdfEvidence: ReportPDFEvidence? = nil, operatorName: String? = nil) {
        self.reportVersion = reportVersion
        self.timestamp = timestamp
        self.jobId = jobId
        self.mode = mode
        self.source = source
        self.destinations = destinations
        self.statistics = statistics
        self.extensions = extensions
        self.performance = performance
        self.verification = verification
        self.results = results
        self.photographyJob = photographyJob
        self.operatorName = operatorName
        self.notes = notes
        self.safeToErase = safeToErase
        self.pdfEvidence = pdfEvidence
    }
}

private extension ResultRow {
    /// Keep the final status machine-readable. Appending "failed" to a
    /// successful retry hid the verified clip from the saved-checksum reader.
    var reportStatus: String {
        if isSuccessStatus && hasUnresolvedCopyFailure { return ResultOutcome.failed.statusText }
        if recopyOutcome == "recovered" && hasVerifiedCopyEvidence { return status }
        return markingNote.map { status + " · " + $0 } ?? status
    }
}

// MARK: - JSON Report Item Structure
public struct JSONReportItem: Codable, Sendable {
    public let path: String
    public let target: String?
    public let status: String
    public let fileExtension: String
    public let checksum: String?
    public let byteCount: Int64?
    public let clipIntegrity: ClipIntegrityFinding?
    public let failureReason: String?
    public let failureDetail: String?
    public let failedOutputMarking: String?
    public let recopyOutcome: String?
    /// A failed row's earlier readback checksum (see `ResultRow`); never on a success.
    public let recordedChecksumBeforeFailure: String?
    /// The file on the backup, when BitMatch added its ASC MHL entry to it.
    public let published: ExtendedChainFile?

    public init(from row: ResultRow) {
        self.path = row.path
        self.target = row.destinationPath ?? row.destination
        self.status = row.status.isEmpty ? "Unknown" : row.reportStatus
        self.failedOutputMarking = row.failedOutputMarking
        self.recopyOutcome = row.recopyOutcome
        self.fileExtension = URL(fileURLWithPath: row.path).pathExtension.uppercased()
        self.checksum = row.checksum
        self.byteCount = row.size
        self.clipIntegrity = row.clipIntegrity
        self.failureReason = row.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.rawValue
        self.failureDetail = row.failureDetail
        self.recordedChecksumBeforeFailure = row.recordedChecksumBeforeFailure
        self.published = row.published
    }
}

// MARK: - Evidence kinds and project evidence

/// What produced the evidence: decides the JSON `mode` and where it is saved.
public enum EvidenceKind: Sendable {
    case copyAndVerify
    case compareFolders
    case masterReport

    public var jsonMode: String {
        switch self {
        case .copyAndVerify: "copy-and-verify"
        case .compareFolders: "compare-folders"
        case .masterReport: "master-report"
        }
    }
}

/// Project details the CSV carries, built by the app from its own project
/// model: the same provenance on every row, plus summary rows at the end.
public struct ProjectCSVEvidence: Sendable {
    public let job: String
    public let photographer: String
    public let camera: String
    public let card: String
    public let packagePath: String
    public let summaryRows: [[String]]

    public init(job: String, photographer: String, camera: String, card: String, packagePath: String, summaryRows: [[String]]) {
        self.job = job
        self.photographer = photographer
        self.camera = camera
        self.card = card
        self.packagePath = packagePath
        self.summaryRows = summaryRows
    }
}

// MARK: - Evidence Writer
public enum EvidenceWriter: Sendable {
    // Name selection and publication must not race another export in this process.
    private static let reportWriteLock = NSLock()
    /// Drive types in evidence come from the system's medium type, not from
    /// whether the filesystem supports cloning.
    static let storageMediumDetector: any StorageMediumDetecting = SystemStorageMediumDetector()

    
    /// `BitMatch_Report_<finish time>.<ext>`. The PDF, CSV, JSON and checksum
    /// files share this name; `ReportScanner` looks for the JSON one.
    public static func reportFileName(finished: Date, pathExtension: String) -> String {
        ReportName.fileName(finished: finished, pathExtension: pathExtension)
    }

    public static func normalizedNotes(_ notes: String) -> String? {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func verificationDescription(for prefs: ReportPrefs) -> (method: String, label: String, algorithm: String?, primaryAlgorithm: ChecksumAlgorithm?) {
        switch prefs.verificationMode {
        case .quick:
            return ("size-only", "Size check only — contents not checksum verified", nil, nil)
        case .standard:
            return ("checksum", "SHA-256 checksum", "SHA-256", .sha256)
        case .thorough:
            return ("checksum", "SHA-256 and MD5 checksums", "SHA-256, MD5", .sha256)
        case .paranoid:
            return ("checksum-and-byte-compare", "SHA-256 checksum and byte comparison", "SHA-256", .sha256)
        case nil:
            return prefs.verifyWithChecksum
                ? ("checksum", "\(prefs.checksumAlgorithm.rawValue) Checksum", prefs.checksumAlgorithm.rawValue, prefs.checksumAlgorithm)
                : ("byte-compare", "Byte-to-Byte Comparison", nil, nil)
        }
    }

    /// Saves the evidence next to the transfer: `Reports/` in the first
    /// backup for Copy & Verify, otherwise the Desktop (or Documents).
    @discardableResult
    public static func write<Project: Codable & Sendable>(kind: EvidenceKind,
                                        destinationURLs: [URL],
                                        pdfData: Data?,
                                        results: [ResultRow],
                                        finished: Date,
                                        checksumAlgorithm: ChecksumAlgorithm?,
                                        jobID: UUID,
                                        started: Date,
                                        duration: TimeInterval,
                                        copyDurationSeconds: TimeInterval? = nil,
                                        verifyDurationSeconds: TimeInterval? = nil,
                                        performanceTelemetry: TransferPerformanceTelemetry? = nil,
                                        sourceURL: URL?,
                                        fileCount: Int,
                                        matchCount: Int,
                                        totalBytesProcessed: Int64,
                                        workers: Int?,
                                        verifyWorkers: Int? = nil,
                                        verifyLanes: Int? = nil,
                                        filesPerSecond: Double,
                                        prefs: ReportPrefs,
                                        generateFullReport: Bool,
                                        projectCSV: ProjectCSVEvidence?,
                                        projectJSON: Project?, safeToErase: Bool? = nil,
                                        verificationScope: VerificationScopeEvidence? = nil,
                                        skipsProven: Bool = false,
                                        excludedFromFileCounts: Set<UUID> = [],
                                        beforePDFWrite: (@Sendable () throws -> Void)? = nil,
                                        replacing: [URL]? = nil,
                                        recordIntendedPaths: (@Sendable ([String]) throws -> Void)? = nil,
                                        recordIntendedFacts: (@Sendable ([ReportFileFact]) throws -> Void)? = nil,
                                        didRemoveStaging: (@Sendable (String) -> Void)? = nil,
                                        didRetainStaging: (@Sendable (String, String) -> Void)? = nil,
                                        beforeStagedReportRead: (@Sendable (URL) -> Void)? = nil,
                                        validatePublication: (@Sendable () throws -> Void)? = nil,
                                        validateReplacement: (@Sendable (URL) throws -> Void)? = nil,
                                        beforePublish: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeRestore: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeRollbackRemoval: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeRollbackUnlinkAction: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeReplacementAction: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeStagingRemoval: (@Sendable (URL) throws -> Void)? = nil,
                                        beforeFlush: (@Sendable (URL) throws -> Void)? = nil,
                                        reportNames: @Sendable (URL) throws -> [String] = { try FileManager.default.contentsOfDirectory(atPath: $0.path) }) async throws -> [URL] {
        try reportWriteLock.withLock {
        let fileName = reportFileName(finished: finished, pathExtension: "pdf")
        
        // Determine save location - auto-save to Reports folder
        let saveDirectory: URL
        if kind == .copyAndVerify, let firstDestination = destinationURLs.first {
            // Save to Reports folder inside first destination
            saveDirectory = firstDestination.appendingPathComponent("Reports", isDirectory: true)
        } else {
            // Fallback to Desktop/Reports or Documents/Reports
            guard let fallbackDir = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                    ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                SharedLogger.error("No valid directory found for saving reports", category: .transfer)
                throw ReportExportError.noSaveLocation
            }
            saveDirectory = fallbackDir.appendingPathComponent("Reports", isDirectory: true)
        }

        try validatePublication?()
        // Create reports directory if it doesn't exist
        do {
            try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        } catch {
            SharedLogger.error("Failed to create reports directory: \(error.localizedDescription)", category: .transfer)
            throw error
        }
        
        func replacement(_ ext: String) -> URL? {
            replacing?.first { $0.lastPathComponent.hasSuffix(".\(ext)") }
        }
        let checksumExtension = "\(checksumAlgorithm?.rawValue.lowercased() ?? "").txt"
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let existingNames = try replacing == nil
            ? reportNames(saveDirectory).filter { $0.hasPrefix(".unsettled-") && $0.contains(base) }
            : []
        func withdrawnNameExists(_ filename: String) -> Bool {
            existingNames.contains { name in
                if ReportName.withdrawnReport(name) == filename { return true }
                // Preserve collision protection for older or noncanonical names.
                guard name.hasPrefix(".unsettled-") else { return false }
                let remainder = String(name.dropFirst(".unsettled-".count))
                if remainder == filename { return true } // Names written by older versions.
                guard let range = remainder.range(of: "-" + filename, options: .backwards) else { return false }
                let tail = remainder[range.upperBound...]
                return tail.isEmpty || (tail.first == "-" && !tail.dropFirst().isEmpty && tail.dropFirst().allSatisfy(\.isNumber))
            }
        }
        var suffix = 1
        var stem = replacing?.first(where: { ["json", "csv", "pdf"].contains($0.pathExtension) })?.deletingPathExtension()
            ?? saveDirectory.appendingPathComponent(base)
        if replacing == nil {
            while true {
                stem = saveDirectory.appendingPathComponent(ReportName.stem(base: base, collision: suffix))
                let extensions = ["pdf", "csv", "json", checksumExtension]
                if extensions.allSatisfy({ ext in
                    !FileManager.default.fileExists(atPath: stem.appendingPathExtension(ext).path)
                        && !withdrawnNameExists(stem.appendingPathExtension(ext).lastPathComponent)
                }) { break }
                suffix += 1
            }
        }
        let pdfURL = replacement("pdf") ?? stem.appendingPathExtension("pdf")
        let csvURL = replacement("csv") ?? stem.appendingPathExtension("csv")
        let jsonURL = replacement("json") ?? stem.appendingPathExtension("json")
        let checksumURL = replacement(checksumExtension) ?? stem.appendingPathExtension(checksumExtension)
        let stagingBase = recordIntendedPaths == nil ? ".BitMatch-report-staging-\(UUID().uuidString)" : ".bitmatch-staging-\(jobID.uuidString)"
        let stagingParent = saveDirectory.resolvingSymlinksInPath()
        var stagingDirectory = stagingParent.appendingPathComponent(stagingBase, isDirectory: true)
        var suffixNumber = 1
        var createdStaging = false
        while true {
            try validatePublication?()
            if mkdir(stagingDirectory.path, 0o700) == 0 {
                createdStaging = true
                do {
                    try Data(jobID.uuidString.utf8).write(to: stagingDirectory.appendingPathComponent(TransferJournal.stagingOwnerMarker), options: .withoutOverwriting)
                } catch {
                    // A path occupied during marker creation is not ours to remove.
                    _ = rmdir(stagingDirectory.path)
                    throw error
                }
                break
            }
            guard errno == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if recordIntendedPaths != nil, TransferJournal.ownsStagingDirectory(stagingDirectory, recordID: jobID) {
                let names = try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path)
                if names == [TransferJournal.stagingOwnerMarker] { break }
            }
            suffixNumber += 1
            stagingDirectory = stagingParent.appendingPathComponent(stagingBase + "-\(suffixNumber)", isDirectory: true)
        }
        var intendedURLs = [csvURL]
        if generateFullReport, checksumAlgorithm != nil { intendedURLs.append(checksumURL) }
        if generateFullReport, pdfData != nil { intendedURLs.append(pdfURL) }
        intendedURLs.append(jsonURL)
        do { try recordIntendedPaths?((intendedURLs + [stagingDirectory]).map(\.path)) }
        catch {
            if createdStaging && (recordIntendedPaths == nil || TransferJournal.ownsStagingDirectory(stagingDirectory, recordID: jobID)) {
                if (try? TransferJournal.removeOwnedStagingDirectory(stagingDirectory, recordID: jobID, facts: [])) == .removed {
                    didRemoveStaging?(stagingDirectory.path)
                }
            }
            throw error
        }
        func staged(_ url: URL) -> URL { stagingDirectory.appendingPathComponent(url.lastPathComponent) }
        func backup(_ url: URL) -> URL { stagingDirectory.appendingPathComponent("backup-" + url.lastPathComponent) }
        func reportFact(_ file: URL, publicURL: URL) throws -> ReportFileFact {
            let pinned = try PinnedReportFile(url: file)
            return ReportFileFact(path: publicURL.path, size: pinned.size, modificationDate: nil,
                                  sha256: pinned.sha256)
        }
        var published: [URL] = []
        var intendedFacts: [String: ReportFileFact] = [:]
        var previousFacts: [String: ReportFileFact] = [:]
        var stagedFiles: [String: PinnedReportFile] = [:]
        var stagedSourceChanged = false
        func flush(_ file: URL) throws {
            try beforeFlush?(file)
            try DurableJSONFile.flushFile(file, what: "the report")
        }
        func flushNames(in folder: URL) throws {
            try beforeFlush?(folder)
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { _ = close(fd) }
            try PinnedDestinationDirectory.synchronizeDirectory(fd)
        }
        func rememberStaged(_ url: URL) throws {
            // The bytes reach the drive before the report gets its final name.
            try flush(staged(url))
            beforeStagedReportRead?(staged(url))
            let pinned = try PinnedReportFile(url: staged(url))
            let fact = ReportFileFact(path: url.path, size: pinned.size, modificationDate: nil, sha256: pinned.sha256)
            stagedFiles[url.path] = pinned
            try recordIntendedFacts?([fact])
            intendedFacts[url.path] = fact
        }
        do {
            // Build the complete report in a hidden directory on the report volume.
            try exportEnhancedCSV(results: results,
                                 to: staged(csvURL),
                                 started: started,
                                 duration: duration,
                                 filesPerSecond: filesPerSecond,
                                 copyDurationSeconds: copyDurationSeconds,
                                 verifyDurationSeconds: verifyDurationSeconds,
                                 performanceTelemetry: performanceTelemetry,
                                 project: projectCSV,
                                 prefs: prefs,
                                 skipsProven: skipsProven,
                                 excludedFromFileCounts: excludedFromFileCounts,
                                 scope: kind == .copyAndVerify && safeToErase != nil
                                     ? (verificationScope ?? prefs.verificationMode.map { VerificationScopeEvidence(selectedMode: $0, results: results, skipFinderViewFiles: prefs.skipFinderViewFiles) })
                                     : nil)
            try rememberStaged(csvURL)
            
            try Task.checkCancellation()
            // Save enhanced JSON report
            try exportEnhancedJSONReport(
                results: results,
                to: staged(jsonURL),
                jobID: jobID,
                started: started,
                finished: finished,
                kind: kind,
                sourceURL: sourceURL,
                destinationURLs: destinationURLs,
                fileCount: fileCount,
                matchCount: matchCount,
                excludedFromFileCounts: excludedFromFileCounts,
                totalBytesProcessed: totalBytesProcessed,
                duration: duration,
                copyDurationSeconds: copyDurationSeconds,
                verifyDurationSeconds: verifyDurationSeconds,
                performanceTelemetry: performanceTelemetry,
                workers: workers,
                verifyWorkers: verifyWorkers,
                verifyLanes: verifyLanes,
                prefs: prefs,
                project: projectJSON,
                safeToErase: safeToErase,
                pdfEvidence: generateFullReport ? pdfData.map {
                    ReportPDFEvidence(filename: pdfURL.lastPathComponent,
                        sha256: SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined())
                } : nil,
                verificationScope: verificationScope,
                skipsProven: skipsProven
            )
            try rememberStaged(jsonURL)
            
            // If checksums were used, auto-export checksum file (no dialog)
            if generateFullReport, let algorithm = checksumAlgorithm {
                try writeRecordedChecksumManifest(results: results, algorithm: algorithm, to: staged(checksumURL))
                try rememberStaged(checksumURL)
            }

            try Task.checkCancellation()
            // Stage the PDF before publishing any component. JSON is the
            // final published component and carries the machine safety claim.
            if generateFullReport, let pdfData {
                try beforePDFWrite?()
                try pdfData.write(to: staged(pdfURL), options: .atomic)
                try rememberStaged(pdfURL)
            }

            var finalURLs = [csvURL]
            if generateFullReport, checksumAlgorithm != nil { finalURLs.append(checksumURL) }
            if generateFullReport, pdfData != nil { finalURLs.append(pdfURL) }
            finalURLs.append(jsonURL)
            // The journal already recorded the provisional export. A replacement
            // must not publish an additional path that recovery cannot withdraw.
            if let replacing, Set(finalURLs) != Set(replacing) {
                throw ReportExportError.replacementFilesChanged
            }
            // Hash the bytes we produced, before any public path can be replaced.
            // The caller runs report export on its detached worker.
            for url in finalURLs where replacing?.contains(url) == true {
                try validatePublication?()
                try validateReplacement?(url)
                let previousBytes = try PinnedReportFile.readContents(url)
                try previousBytes.write(to: backup(url), options: .withoutOverwriting)
                previousFacts[url.path] = try reportFact(backup(url), publicURL: url)
            }
            for url in finalURLs {
                try Task.checkCancellation()
                try beforePublish?(url)
                try validatePublication?()
                let source: PinnedReportFile
                do {
                    guard let pinned = stagedFiles[url.path] else {
                        throw PinnedReportFile.IdentityChanged(path: staged(url).path)
                    }
                    source = pinned
                    try source.requireUnchanged()
                    guard source.sha256 == intendedFacts[url.path]?.sha256 else {
                        throw PinnedReportFile.IdentityChanged(path: staged(url).path)
                    }
                } catch {
                    stagedSourceChanged = true
                    throw error
                }
                if replacing?.contains(url) == true {
                    let occupant: PinnedReportFile
                    do { occupant = try PinnedReportFile(url: url) }
                    catch is PinnedReportFile.IdentityChanged { throw ReportReplacementOwnershipError(path: url.path, changed: true) }
                    catch { throw ReportReplacementOwnershipError(path: url.path) }
                    guard occupant.sha256 == previousFacts[url.path]?.sha256 else {
                        throw ReportReplacementOwnershipError(path: url.path, changed: true)
                    }
                    try validateReplacement?(url)
                    do { try occupant.replace(with: staged(url), beforeAction: {
                        try beforeReplacementAction?(url)
                        do { try source.requireUnchanged() }
                        catch { stagedSourceChanged = true; throw error }
                    }) }
                    catch is PinnedReportFile.IdentityChanged { throw ReportReplacementOwnershipError(path: url.path, changed: true) }
                    catch let error as PinnedReportFile.ActionFailed { throw error }
                    catch { throw ReportReplacementOwnershipError(path: url.path) }
                } else {
                    do { try source.publish(to: url) }
                    catch let error as PinnedReportFile.ActionFailed {
                        let underlying = error.underlying as NSError
                        var occupant = stat()
                        if (underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EEXIST)) || lstat(url.path, &occupant) == 0 {
                            throw ReportPublicationCollision(path: url.path)
                        }
                        throw error
                    }
                    catch let unsettled as ReportExportError { throw unsettled }
                    catch let collision as NSError where collision.domain == NSPOSIXErrorDomain && collision.code == Int(EEXIST) {
                        throw ReportPublicationCollision(path: url.path)
                    }
                    catch let identityChanged as PinnedReportFile.IdentityChanged { stagedSourceChanged = true; throw identityChanged }
                }
                published.append(url)
            }

            // Then the names, and the backup's own entry for a new Reports
            // folder. The full flush of the last file takes them out of the
            // drive's cache, so unplugging now cannot lose the reports.
            try validatePublication?()
            try flushNames(in: saveDirectory)
            if kind == .copyAndVerify, let backupFolder = destinationURLs.first { try flushNames(in: backupFolder) }
            try flush(jsonURL)

            // Cleanup is part of publication: a failed removal must not be
            // reported as success while provisional evidence remains behind.
            try beforeStagingRemoval?(stagingDirectory)
            let cleanup = try TransferJournal.removeOwnedStagingDirectory(stagingDirectory, recordID: jobID,
                facts: Array(intendedFacts.values) + Array(previousFacts.values))
            switch cleanup {
            case .removed: didRemoveStaging?(stagingDirectory.path)
            case .retained(let note): didRetainStaging?(stagingDirectory.path, note)
            }
            SharedLogger.info("Report auto-saved successfully to: \(pdfURL.path)")
            return published

        } catch {
            let originalError = error
            var cleanupErrors: [String] = []
            var pendingPaths: [String] = []
            func changed(_ url: URL) {
                cleanupErrors.append("a file at \(url.path) changed during publication and was left in place")
                pendingPaths.append(url.path)
            }
            for url in published.reversed() {
                do {
                    try validatePublication?()
                    let pinned: PinnedReportFile
                    do { pinned = try PinnedReportFile(url: url) }
                    catch is PinnedReportFile.IdentityChanged { changed(url); continue }
                    catch {
                        cleanupErrors.append("a file at \(url.path) could not be verified and was left in place")
                        pendingPaths.append(url.path)
                        continue
                    }
                    guard let expected = intendedFacts[url.path]?.sha256, pinned.sha256 == expected else {
                        changed(url)
                        continue
                    }
                    try beforeRollbackRemoval?(url)
                    // Withdraw the new verdict before attempting restoration.
                    do { try pinned.remove(beforeAction: { try beforeRollbackUnlinkAction?(url) }) }
                    catch is PinnedReportFile.IdentityChanged { changed(url); continue }
                    catch let error as PinnedReportFile.ActionFailed {
                        cleanupErrors.append(error.localizedDescription)
                        pendingPaths.append(url.path)
                        continue
                    }
                    catch {
                        cleanupErrors.append("a file at \(url.path) could not be verified and was left in place")
                        pendingPaths.append(url.path)
                        continue
                    }
                    if replacing?.contains(url) == true {
                        try beforeRestore?(url)
                        // Restore only the backup whose bytes were recorded before publication.
                        let saved: PinnedReportFile
                        do { saved = try PinnedReportFile(url: backup(url)) }
                        catch { throw FileOperationError.unsafeOperation("a file at \(backup(url).path) could not be verified and was left in place") }
                        guard let previous = previousFacts[url.path]?.sha256, saved.sha256 == previous else {
                            throw FileOperationError.unsafeOperation("The saved report at \(backup(url).path) changed during publication")
                        }
                        // Never overwrite a file that arrived after withdrawal.
                        do {
                            try saved.publish(to: url)
                        } catch {
                            if let current = try? reportFact(url, publicURL: url).sha256,
                               current == previousFacts[url.path]?.sha256 {
                                continue
                            }
                            var occupant = stat()
                            if lstat(url.path, &occupant) == 0 {
                                changed(url)
                                continue
                            }
                            throw error
                        }
                    }
                }
                catch {
                    cleanupErrors.append("\(url.path): \(error.localizedDescription)")
                    pendingPaths.append(url.path)
                }
            }
            if let unsettled = originalError as? ReportExportError, !unsettled.pendingWithdrawalPaths.isEmpty {
                pendingPaths += unsettled.pendingWithdrawalPaths
                cleanupErrors.append("publication cleanup is pending")
            }
            if stagedSourceChanged {
                cleanupErrors.append("staged report changed and was left in place at \(stagingDirectory.path)")
            }
            if cleanupErrors.isEmpty && FileManager.default.fileExists(atPath: stagingDirectory.path) {
                do {
                    let cleanup = try TransferJournal.removeOwnedStagingDirectory(stagingDirectory, recordID: jobID,
                        facts: Array(intendedFacts.values) + Array(previousFacts.values))
                    switch cleanup {
                    case .removed: didRemoveStaging?(stagingDirectory.path)
                    case .retained(let note): cleanupErrors.append(note)
                    }
                }
                catch { cleanupErrors.append("\(stagingDirectory.path): \(error.localizedDescription)") }
            }
            SharedLogger.info("Report export error: \(originalError.localizedDescription)")
            guard cleanupErrors.isEmpty else {
                let retained = recordIntendedPaths != nil ? [stagingDirectory.path] :
                    ((try? FileManager.default.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil).map(\.path))
                    ?? [pdfURL, csvURL, jsonURL, checksumURL].flatMap { [staged($0).path, backup($0).path] })
                throw ReportExportError.unsettledReports("\(originalError.localizedDescription); \(cleanupErrors.joined(separator: "; "))", Array(Set(retained + pendingPaths)).sorted())
            }
            throw originalError
        }
        }
    }
    
    // MARK: - Enhanced CSV Export
    private static func exportEnhancedCSV(results: [ResultRow],
                                          to url: URL,
                                          started: Date,
                                          duration: TimeInterval,
                                          filesPerSecond: Double,
                                          copyDurationSeconds: TimeInterval?,
                                          verifyDurationSeconds: TimeInterval?,
                                          performanceTelemetry: TransferPerformanceTelemetry?,
                                          project: ProjectCSVEvidence? = nil,
                                          prefs: ReportPrefs? = nil,
                                          skipsProven: Bool,
                                          excludedFromFileCounts: Set<UUID>,
                                          scope: VerificationScopeEvidence? = nil) throws {
        let csvContent = try makeEnhancedCSV(
            results: results,
            started: started,
            duration: duration,
            filesPerSecond: filesPerSecond,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            performanceTelemetry: performanceTelemetry,
            project: project,
            prefs: prefs,
            scope: scope,
            skipsProven: skipsProven,
            excludedFromFileCounts: excludedFromFileCounts
        )
        try csvContent.data(using: .utf8)?.write(to: url)
    }

    public static func makeEnhancedCSV(
        results: [ResultRow],
        started: Date,
        duration: TimeInterval,
        filesPerSecond: Double,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        project: ProjectCSVEvidence?,
        prefs: ReportPrefs? = nil,
        scope: VerificationScopeEvidence? = nil,
        skipsProven: Bool = false,
        excludedFromFileCounts: Set<UUID> = []
    ) throws -> String {
        var csvContent = csvRow([
            "Status", "File Path", "Target Path", "Job", "Photographer", "Camera", "Card", "Package Path", "Details", "Timestamp", "Bytes", "Checksum"
        ])
        
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]
        
        for result in results {
            let status = result.reportStatus
            let path = result.path
            let target = result.destinationPath ?? result.destination ?? "—"
            let job = project?.job ?? ""
            let photographer = project?.photographer ?? ""
            let camera = project?.camera ?? ""
            let card = project?.card ?? ""
            let packagePath = project?.packagePath ?? ""
            let details: String
            if result.hasVerifiedCopyEvidence && prefs?.verificationMode != .quick {
                details = result.recopyOutcome == "recovered"
                    ? "Verified after one re-copy" + (result.markingNote.map { " · " + $0 } ?? "")
                    : "Verified"
            } else {
                let reason = result.failureDetail ?? result.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.rowNote
                details = reason.map { status + " · " + $0 } ?? status
            }
            
            // Per-file times are not measured; the column stays for existing
            // spreadsheets but is empty rather than interpolated (Promise 3).
            // The run's measured start and finish are in the summary.
            let timestamp = ""

            // The row is about the backup, so it gives what is there, like
            // the checksum list. The JSON has the card's values as well.
            csvContent += csvRow([
                status, path, target, job, photographer, camera, card, packagePath, details, timestamp,
                String(result.published?.size ?? result.size), result.published?.sha256 ?? result.checksum ?? ""
            ])
        }
        
        // Add summary at the end
        csvContent += "\n# Summary\n"
        // The JSON's totalFiles: skipped Finder view files are listed above
        // but were never copied, so they are not counted.
        csvContent += csvRow(["Total Files", String(results.filter { $0.isInSelectedPlan && !excludedFromFileCounts.contains($0.id) }.count)])
        if results.contains(where: { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }) {
            let scope = TransferSelectionEvidence(results: results, excludedFromFileCounts: excludedFromFileCounts)
            csvContent += csvRow(["Selection Policy", scope.policy])
            csvContent += csvRow(["Recorded Source Files", String(scope.sourceFileCount)])
            csvContent += csvRow(["Selected Recorded Source Files", String(scope.selectedFileCount)])
            csvContent += csvRow(["Excluded Source Files", String(scope.excludedFileCount)])
            csvContent += csvRow(["Whole Card Backed Up", "No — keep the source"])
        }
        // Skipped Finder view files are listed above with their own status;
        // one line says how many, never "excluded".
        if let skipLine = TransferCompletion.finderMetadataSkipSummary(results: results, skipsProven: skipsProven) {
            csvContent += csvRow(["Finder View Files", skipLine])
        }
        csvContent += csvRow(["Started", dateFormatter.string(from: started)])
        csvContent += csvRow(["Finished", dateFormatter.string(from: started.addingTimeInterval(duration))])
        // Verified and copied-but-unverified are counted apart (Promise 2):
        // a Quick copy is not a match.
        let verified = results.filter { row in
            if prefs?.verificationMode == nil { return row.isVerifiedStatus && !row.hasUnresolvedCopyFailure }
            return prefs?.verificationMode != .quick && row.hasVerifiedCopyEvidence
        }.count
        let copied = results.filter { $0.isSuccessStatus && !$0.hasUnresolvedCopyFailure }.count
        csvContent += csvRow(["Verified", String(verified)])
        csvContent += csvRow(["Copied, not verified", String(copied - verified)])
        csvContent += csvRow(["Issues", String(results.filter { isReportIssue($0, skipsProven: skipsProven) }.count)])
        if let scope {
            csvContent += csvRow(["Selected Mode", scope.selectedMode.rawValue])
            csvContent += csvRow(["Selected Mode Checks", scope.configuredChecks ?? "Not recorded for this attempt"])
            csvContent += csvRow(["Recorded Selected Source Files", String(scope.recordedSelectedSourceFiles)])
            csvContent += csvRow(["Recorded Selected Backup Results", String(scope.recordedSelectedResults)])
            csvContent += csvRow(["Recorded Verified Backup Results", String(scope.recordedVerifiedResults)])
            csvContent += csvRow(["Recorded Excluded Source Files", String(scope.recordedExcludedSourceFiles)])
            if scope.recordedSkippedFinderMetadata > 0 {
                csvContent += csvRow(["Recorded Skipped Finder View Files", String(scope.recordedSkippedFinderMetadata)])
            }
            if let setting = scope.finderViewFilesSettingLine {
                csvContent += csvRow(["Finder View Files Setting", setting])
            }
            csvContent += csvRow(["Evidence Scope", "Recorded results only; selected mode does not prove every check finished"])
        }
        csvContent += csvRow(["Duration", "\(String(format: "%.2f", duration)) seconds"])
        if copyDurationSeconds != nil || verifyDurationSeconds != nil {
            csvContent += csvRow(["Copy Duration", copyDurationSeconds.map { "\(String(format: "%.2f", $0)) seconds" } ?? ""])
            csvContent += csvRow(["Verify Duration", verifyDurationSeconds.map { "\(String(format: "%.2f", $0)) seconds" } ?? ""])
        }
        if let telemetry = performanceTelemetry {
            csvContent += csvRow(["Copy/Verify Overlap", telemetry.overlapDurationSeconds.map { "\(String(format: "%.2f", $0)) seconds" } ?? ""])
            csvContent += csvRow(["Copy Bytes", telemetry.copyBytes.map { String($0) } ?? ""])
            csvContent += csvRow(["Verify Bytes Read", telemetry.verifyBytes.map { String($0) } ?? ""])
            csvContent += csvRow(["ASC MHL Duration", telemetry.mhlDurationSeconds.map { "\(String(format: "%.2f", $0)) seconds" } ?? ""])
            csvContent += csvRow(["ASC MHL Bytes Read", telemetry.mhlBytes.map { String($0) } ?? ""])
            csvContent += csvRow(["Destination Rereads Avoided", String(telemetry.destinationRereadsAvoided)])
            csvContent += csvRow(["Source Rereads Avoided", String(telemetry.sourceRereadsAvoided)])
        }
        csvContent += csvRow(["Files/Second", String(format: "%.2f", filesPerSecond)])
        for row in project?.summaryRows ?? [] {
            csvContent += csvRow(row)
        }
        
        if let prefs {
            csvContent += csvRow(["Verification", verificationDescription(for: prefs).label])
            if let operatorName = normalizedNotes(prefs.operatorName) {
                csvContent += csvRow(["Operator", operatorName])
            }
            if let notes = normalizedNotes(prefs.notes) {
                csvContent += csvRow(["Notes", notes])
            }
        }
        return csvContent
    }
    
    // MARK: - Enhanced JSON Report Export (FIXED)
    private static func exportEnhancedJSONReport<Project: Codable & Sendable>(results: [ResultRow],
                                                 to url: URL,
                                                 jobID: UUID,
                                                 started: Date,
                                                 finished: Date,
                                                 kind: EvidenceKind,
                                                 sourceURL: URL?,
                                                 destinationURLs: [URL],
                                                 fileCount: Int,
                                                 matchCount: Int,
                                                 excludedFromFileCounts: Set<UUID>,
                                                 totalBytesProcessed: Int64,
                                                 duration: TimeInterval,
                                                 copyDurationSeconds: TimeInterval?,
                                                 verifyDurationSeconds: TimeInterval?,
                                                 performanceTelemetry: TransferPerformanceTelemetry?,
                                                 workers: Int?,
                                                 verifyWorkers: Int? = nil,
                                                 verifyLanes: Int? = nil,
                                                 prefs: ReportPrefs,
                                                 project: Project?,
                                                 safeToErase: Bool? = nil,
                                                 pdfEvidence: ReportPDFEvidence? = nil,
                                                 verificationScope: VerificationScopeEvidence? = nil,
                                                 skipsProven: Bool) throws {
        let report = try makeEnhancedJSONReport(
            results: results,
            jobID: jobID,
            started: started,
            finished: finished,
            kind: kind,
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            fileCount: fileCount,
            matchCount: matchCount,
            totalBytesProcessed: totalBytesProcessed,
            duration: duration,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            performanceTelemetry: performanceTelemetry,
            workers: workers,
            verifyWorkers: verifyWorkers,
            verifyLanes: verifyLanes,
            prefs: prefs,
            project: project, safeToErase: safeToErase, pdfEvidence: pdfEvidence, verificationScope: verificationScope,
            skipsProven: skipsProven,
            excludedFromFileCounts: excludedFromFileCounts
        )
        try encodeEnhancedJSONReport(report).write(to: url, options: .withoutOverwriting)
    }

    /// The bytes written for a JSON report. `ReportScanner` reads these back.
    public static func encodeEnhancedJSONReport<Project>(_ report: EnhancedJSONReport<Project>) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(report)
    }

    public static func makeEnhancedJSONReport<Project: Codable & Sendable>(
        results: [ResultRow],
        jobID: UUID,
        started: Date,
        finished: Date,
        kind: EvidenceKind,
        sourceURL: URL?,
        destinationURLs: [URL],
        fileCount: Int,
        matchCount: Int,
        totalBytesProcessed: Int64,
        duration: TimeInterval,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        workers: Int?,
        verifyWorkers: Int? = nil,
        verifyLanes: Int? = nil,
        prefs: ReportPrefs,
        project: Project?,
        safeToErase: Bool? = nil,
        pdfEvidence: ReportPDFEvidence? = nil,
        verificationScope: VerificationScopeEvidence? = nil,
        skipsProven: Bool = false,
        excludedFromFileCounts: Set<UUID> = []
    ) throws -> EnhancedJSONReport<Project> {
        let safeToErase = results.contains { ResultOutcome(statusText: $0.status) == .excludedAppleDouble } ? false : safeToErase
        // Calculate file extensions breakdown
        var extensions: [String: Int] = [:]
        var largestFile: EnhancedJSONReport<Project>.FileInfo?
        var smallestFile: EnhancedJSONReport<Project>.FileInfo?
        var maxSize: Int64 = 0
        var minSize: Int64 = Int64.max
        
        for result in results where result.isInSelectedPlan && !excludedFromFileCounts.contains(result.id) {
            let url = URL(fileURLWithPath: result.path)
            let ext = url.pathExtension.uppercased()
            if !ext.isEmpty {
                extensions[ext, default: 0] += 1
            }
            
            // Track largest and smallest files
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                let fileSize = Int64(size)
                if fileSize > maxSize {
                    maxSize = fileSize
                    largestFile = EnhancedJSONReport<Project>.FileInfo(path: result.path, size: fileSize)
                }
                if fileSize < minSize {
                    minSize = fileSize
                    smallestFile = EnhancedJSONReport<Project>.FileInfo(path: result.path, size: fileSize)
                }
            }
        }
        
        // Calculate issues by type
        var issuesByType: [String: Int] = [:]
        for result in results.filter({ isReportIssue($0, skipsProven: skipsProven) }) {
            let key = normalizedStatus(result.status)
            issuesByType[key, default: 0] += 1
        }
        
        // Calculate performance metrics
        let throughputMBps = duration > 0 ? Double(totalBytesProcessed) / duration / 1_048_576 : 0
        let averageFileSize = fileCount > 0 ? totalBytesProcessed / Int64(fileCount) : 0
        let filesPerSecond = duration > 0 ? Double(fileCount) / duration : 0
        
        // Detect drive type for source
        let sourceDriveType = sourceURL.map { Self.storageMediumDetector.mediumKind(for: $0).reportLabel } ?? "Unknown"
        
        // Result rows are per source file per backup. The source card totals
        // count each original once; performance/statistics retain all copies.
        // A skipped Finder view file was never copied, so it is not counted
        // (the scope's recorded selected files leave it out the same way).
        let sourceRows = Dictionary(grouping: results.filter { $0.isInSelectedPlan && !excludedFromFileCounts.contains($0.id) }, by: \.path)
        let sourceBytes = sourceRows.values.reduce(into: Int64(0)) { total, rows in
            let size = max(0, rows.map(\.size).max() ?? 0)
            let sum = total.addingReportingOverflow(size)
            total = sum.overflow ? Int64.max : sum.partialValue
        }
        let sourceInfo = EnhancedJSONReport<Project>.SourceInfo(
            path: sourceURL?.path ?? "—",
            name: sourceURL.map(VolumeRoute.cardName(for:)) ?? "—",
            totalSize: sourceBytes,
            fileCount: sourceRows.count,
            cameraDetected: nil, // Could be detected if needed
            driveType: sourceDriveType
        )
        
        // Create destination info array
        let destinationInfos: [EnhancedJSONReport<Project>.DestinationInfo] = destinationURLs.map { destURL in
            // Detect drive type for each destination
            let destDriveType = Self.storageMediumDetector.mediumKind(for: destURL).reportLabel
            
            // Get available space
            let availableSpace: Int64 = {
                do {
                    let resourceValues = try destURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                    return Int64(resourceValues.volumeAvailableCapacity ?? 0)
                } catch {
                    return 0
                }
            }()
            
            return EnhancedJSONReport<Project>.DestinationInfo(
                path: destURL.path,
                name: destURL.lastPathComponent,
                availableSpace: availableSpace,
                driveType: destDriveType,
                copyDuration: nil,
                verifyDuration: nil
            )
        }
        
        // Create the enhanced report
        var report = EnhancedJSONReport<Project>(
            reportVersion: safeToErase == nil ? "3.0" : "3.1",
            timestamp: finished,
            jobId: jobID,
            mode: kind.jsonMode,
            source: sourceInfo,
            destinations: destinationInfos,
            statistics: EnhancedJSONReport<Project>.Statistics(
                totalFiles: fileCount,
                totalBytes: totalBytesProcessed,
                matches: matchCount,
                // Failed and unproven skipped rows are issues; a copied-but-
                // unverified file is neither a match nor an issue.
                issues: results.filter { isReportIssue($0, skipsProven: skipsProven) }.count,
                successRate: fileCount > 0 ? Double(matchCount) / Double(fileCount) * 100 : 100,
                averageFileSize: averageFileSize,
                largestFile: largestFile,
                smallestFile: smallestFile,
                excluded: results.contains { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }
                    ? results.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }.count : nil,
                skippedFinderViewFiles: results.contains(where: \.isSkippedFinderMetadata)
                    ? Set(results.filter(\.isSkippedFinderMetadata).map(\.path)).count : nil
            ),
            extensions: extensions,
            performance: EnhancedJSONReport<Project>.Performance(
                totalDuration: duration,
                copyDurationSeconds: copyDurationSeconds,
                verifyDurationSeconds: verifyDurationSeconds,
                overlapDurationSeconds: performanceTelemetry?.overlapDurationSeconds,
                copyBytes: performanceTelemetry?.copyBytes,
                verifyBytes: performanceTelemetry?.verifyBytes,
                mhlDurationSeconds: performanceTelemetry?.mhlDurationSeconds,
                mhlBytes: performanceTelemetry?.mhlBytes,
                destinationRereadsAvoided: performanceTelemetry?.destinationRereadsAvoided,
                sourceRereadsAvoided: performanceTelemetry?.sourceRereadsAvoided,
                throughputMBps: throughputMBps,
                peakSpeedMBps: nil,
                averageSpeedMBps: throughputMBps,
                filesPerSecond: filesPerSecond,
                workers: workers,
                verifyWorkers: verifyWorkers,
                verifyLanes: verifyLanes,
                bottleneck: nil // Could be determined by analyzing speeds
            ),
            verification: EnhancedJSONReport<Project>.Verification(
                method: verificationDescription(for: prefs).method,
                algorithm: verificationDescription(for: prefs).algorithm,
                issuesByType: issuesByType,
                checksumCache: nil, // Would need to track cache stats during operation
                scope: kind == .copyAndVerify && safeToErase != nil
                    ? (verificationScope ?? prefs.verificationMode.map { VerificationScopeEvidence(selectedMode: $0, results: results, skipFinderViewFiles: prefs.skipFinderViewFiles) })
                    : nil
            ),
            results: results.map { JSONReportItem(from: $0) },
            photographyJob: project,
            notes: normalizedNotes(prefs.notes),
            safeToErase: safeToErase, pdfEvidence: pdfEvidence, operatorName: normalizedNotes(prefs.operatorName)
        )
        if results.contains(where: { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }) {
            report.selection = TransferSelectionEvidence(results: results, excludedFromFileCounts: excludedFromFileCounts)
        }
        return report
    }
    
    /// Automatic reports use the checksums retained by verification. Re-reading
    /// files later would replace the evidence and outlive the transfer's access lease.
    public static func writeRecordedChecksumManifest(results: [ResultRow], algorithm: ChecksumAlgorithm, to url: URL) throws {
        // shasum --strict counts a blank separator as a malformed checksum.
        var content = "# BitMatch Checksum Manifest\n# Algorithm: \(algorithm.rawValue)\n# Format: CHECKSUM  FILENAME\n"
        for row in results where row.isSuccessStatus {
            try Task.checkCancellation()
            // The list is for checking the backup, so it gives what is there.
            guard !row.hasUnresolvedCopyFailure, let recorded = row.checksum, !recorded.isEmpty else {
                throw ReportExportError.missingChecksum(row.path)
            }
            let checksum = algorithm == .sha256 ? row.published?.sha256 ?? recorded : recorded
            let path = row.destinationPath ?? row.path
            // GNU checksum escaping preserves filenames containing backslashes or newlines.
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\n", with: "\\n")
            content += (escaped == path ? "" : "\\") + checksum + "  " + escaped + "\n"
        }
        try Task.checkCancellation()
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func csvRow(_ values: [String]) -> String {
        values.map(escapeCSV).joined(separator: ",") + "\n"
    }

    private static func escapeCSV(_ string: String) -> String {
        let neutralized = neutralizeCSVFormula(string)
        // Delimiters are ASCII bytes. A combining mark can make the comma
        // or quote part of a different Swift Character.
        if neutralized.utf8.contains(where: { $0 == 44 || $0 == 34 || $0 == 10 || $0 == 13 }) {
            var output = "\""
            for scalar in neutralized.unicodeScalars {
                if scalar.value == 34 { output.append("\"") }
                output.unicodeScalars.append(scalar)
            }
            output.append("\"")
            return output
        }
        return neutralized
    }

    private static func neutralizeCSVFormula(_ string: String) -> String {
        guard let firstContentScalar = string.unicodeScalars.first(where: {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }), ["=", "+", "-", "@"].contains(String(firstContentScalar)) else {
            return string
        }
        return "'\(string)"
    }
    
    private static func isReportIssue(_ row: ResultRow, skipsProven: Bool) -> Bool {
        (!row.isSuccessStatus || row.hasUnresolvedCopyFailure)
            && ResultOutcome(statusText: row.status) != .excludedAppleDouble
            && !(row.isSkippedFinderMetadata && skipsProven)
    }

    private static func normalizedStatus(_ status: String) -> String {
        status.isEmpty ? "Unknown" : status
    }
}
