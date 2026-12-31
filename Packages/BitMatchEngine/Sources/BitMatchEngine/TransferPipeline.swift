// TransferPipeline.swift - One copy-and-verify run, from the card's
// manifest to one verified result per file per backup.
import Foundation
import Synchronization

private func verifyReadbackError(_ error: Error) -> NSError {
    let original = error as NSError
    var info = ResultFailureReason.details(of: error)
    let sourceFault = (info[ResultFailureReason.userInfoKey] as? String).flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault == true
    if info[ResultFailureReason.userInfoKey] == nil { info[ResultFailureReason.userInfoKey] = ResultFailureReason.destinationReadbackFailed.rawValue }
    let phase = sourceFault ? "verify source read" : "verify readback"
    info["BitMatchFailureDetail"] = "\(phase): \(original.domain) (\(original.code)): \(original.localizedDescription)"
    return NSError(domain: original.domain, code: original.code, userInfo: info)
}

private struct FileResultKey: Hashable {
    let sourceRelativePath: String
    let destinationIndex: Int
}

/// Everything one run records, in one place: the result rows (a verify row
/// replaces the copy row for the same file and backup), how many files are
/// copied and verified, per-backup progress, and when to report progress
/// (the first and last copy always; otherwise at most once per throttle
/// interval, and the last verify always).
public actor RunLedger {
    public struct Snapshot: Sendable {
        public let filesCopied: Int
        public let bytesCopied: Int64
        public let filesVerified: Int
        public let reusedCopies: Int
        public let perDestinationTotals: [Int]
        public let perDestinationCompleted: [Int]
        public let perDestinationFailed: [Int]
    }

    public struct Event: Sendable {
        public let snapshot: Snapshot
        /// Report progress for this change.
        public let emit: Bool
        /// Worth a log line (every 25 copies and the last one).
        public let log: Bool
    }

    private let totalFiles: Int
    private let throttle: TimeInterval
    private var rows: [FileOperationResult] = []
    private var rowIndex: [FileResultKey: Int] = [:]
    private var filesCopied = 0
    private var bytesCopied: Int64 = 0
    private var filesVerified = 0
    private var reusedCopies = 0
    private var perDestinationCompleted: [Int]
    private var perDestinationFailed: [Int]
    private let perDestinationTotals: [Int]
    private var lastEmit = Date.distantPast
    private var lastLoggedCopies = 0

    public init(destinationCount: Int, filesPerDestination: Int, throttle: TimeInterval) {
        totalFiles = destinationCount * filesPerDestination
        self.throttle = throttle
        perDestinationCompleted = Array(repeating: 0, count: destinationCount)
        perDestinationFailed = Array(repeating: 0, count: destinationCount)
        perDestinationTotals = Array(repeating: filesPerDestination, count: destinationCount)
    }

    /// A file copied (or reused) on backup `destination`.
    public func recordCopy(
        _ row: FileOperationResult,
        relativePath: String,
        destination: Int,
        now: Date
    ) -> Event {
        store(row, relativePath: relativePath, destination: destination)
        filesCopied += 1
        if row.wasReused { reusedCopies += 1 }
        bytesCopied += max(0, row.fileSize)
        completeOne(on: destination)
        let log = filesCopied - lastLoggedCopies >= 25 || filesCopied == totalFiles
        if log { lastLoggedCopies = filesCopied }
        let firstOrLast = filesCopied <= 1 || filesCopied >= totalFiles
        return Event(snapshot: snapshot(), emit: shouldEmit(now: now, force: firstOrLast), log: log)
    }

    /// A file that could not be copied to backup `destination`.
    public func recordCopyFailure(
        _ row: FileOperationResult,
        relativePath: String,
        destination: Int
    ) {
        // A second failure for the same file only refines the reason.
        let counted = alreadyFailed(relativePath: relativePath, destination: destination)
        store(row, relativePath: relativePath, destination: destination)
        guard !counted else { return }
        filesCopied += 1
        completeOne(on: destination)
        if perDestinationFailed.indices.contains(destination) { perDestinationFailed[destination] += 1 }
    }

    /// A pipelined verify's outcome. The last verify always reports.
    public func recordVerify(
        _ row: FileOperationResult,
        relativePath: String,
        destination: Int,
        now: Date
    ) -> Event {
        store(row, relativePath: relativePath, destination: destination)
        filesVerified += 1
        return Event(snapshot: snapshot(), emit: shouldEmit(now: now, force: filesVerified >= totalFiles), log: false)
    }

    /// A pipelined verify that failed with an error.
    public func recordVerifyFailure(
        _ row: FileOperationResult,
        relativePath: String,
        destination: Int
    ) {
        store(row, relativePath: relativePath, destination: destination)
        filesVerified += 1
    }

    /// The sequential pass counts a verify as it starts it.
    public func beginSequentialVerify(now: Date) -> Event {
        filesVerified += 1
        return Event(snapshot: snapshot(), emit: shouldEmit(now: now, force: filesVerified >= totalFiles), log: false)
    }

    /// A row with no counting (the sequential pass's outcome).
    public func record(_ row: FileOperationResult, relativePath: String, destination: Int) {
        store(row, relativePath: relativePath, destination: destination)
    }

    public func snapshot() -> Snapshot {
        Snapshot(filesCopied: filesCopied, bytesCopied: bytesCopied, filesVerified: filesVerified, reusedCopies: reusedCopies,
                 perDestinationTotals: perDestinationTotals, perDestinationCompleted: perDestinationCompleted,
                 perDestinationFailed: perDestinationFailed)
    }

    public func results() -> [FileOperationResult] { rows }

    func result(relativePath: String, destination: Int) -> FileOperationResult? {
        guard let index = rowIndex[FileResultKey(
            sourceRelativePath: relativePath,
            destinationIndex: destination
        )] else { return nil }
        return rows[index]
    }

    /// Completion coverage gates add failures for rows that were successful.
    /// They must not replace a more specific copy or verification failure.
    func alreadyFailed(relativePath: String, destination: Int) -> Bool {
        guard let index = rowIndex[FileResultKey(
            sourceRelativePath: relativePath,
            destinationIndex: destination
        )] else { return false }
        return !rows[index].success
    }

    func hasSuccessfulCoverage(
        destination: Int,
        sourcePaths: [String],
        verificationMode: VerificationMode
    ) -> Bool {
        sourcePaths.allSatisfy { path in
            guard let index = rowIndex[FileResultKey(sourceRelativePath: path, destinationIndex: destination)] else {
                return false
            }
            let row = rows[index]
            return row.success && (verificationMode == .quick || row.verificationResult?.isValid == true)
        }
    }

    private func store(_ row: FileOperationResult, relativePath: String, destination: Int) {
        let key = FileResultKey(sourceRelativePath: relativePath, destinationIndex: destination)
        if let index = rowIndex[key] {
            // A failure is final for this run: a later verify pass may not
            // turn a failed copy (e.g. a folder that failed to save after
            // publish) back into a success.
            if !rows[index].success && row.success { return }
            // Nor may a later backup failure hide that the card misread.
            func isCardFault(_ row: FileOperationResult) -> Bool {
                row.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault == true
            }
            if !rows[index].success, isCardFault(rows[index]), !isCardFault(row) { return }
            rows[index] = row.preservingReuse(rows[index].wasReused)
        } else {
            rowIndex[key] = rows.count
            rows.append(row)
        }
    }

    private func completeOne(on destination: Int) {
        guard perDestinationCompleted.indices.contains(destination) else { return }
        perDestinationCompleted[destination] += 1
    }

    private func shouldEmit(now: Date, force: Bool) -> Bool {
        guard force || now.timeIntervalSince(lastEmit) >= throttle else { return false }
        lastEmit = now
        return true
    }
}

/// One copied file waiting to be verified.
private struct VerifyJob: Sendable {
    let source: URL
    let destination: URL
    let relativePath: String
    let fileSize: Int64
    let destinationIndex: Int
    let pinnedRoot: PinnedDestinationDirectory
    let sourceReadEvidence: DestinationWriter.SourceReadEvidence?
    /// Copy order within the run, recorded in diagnostics instead of a name.
    let ordinal: Int
}

extension TransferPipeline {
    /// One verify lane per backup drive: backups on the same physical drive
    /// (any partition or APFS container of it) share a lane so a spinning
    /// drive never reads two of its files at once. A drive that cannot be
    /// identified shares a conservative lane with other unidentified drives.
    static func verifyLaneKeys(for destinations: [URL], detector: any StorageMediumDetecting) -> [String] {
        destinations.map { url in
            if let identity = detector.driveIdentity(for: url) { return "drive:\(identity)" }
            return "unidentified"
        }
    }

    /// The final gate's check of a `.DS_Store`, or its companion, on the card: one skipped at
    /// Start that is still there, or one that appeared during the run.
    /// Vanishing between the scan and this open is not a change; anything
    /// that cannot be proven a Finder view file again is. A file that changed
    /// while being read (Finder saving it) is read once more before it is
    /// called changed. Cancellation and POSIX read errors throw, so the run
    /// says the card could not be read rather than that it changed.
    static func isStillFinderViewFile(_ entry: FileEntry, checkCancellation: @Sendable () throws -> Void) throws -> Bool {
        do {
            do {
                return try classifyOnce(entry, checkCancellation: checkCancellation)
            } catch is FinderMetadataSelection.MetadataChanged {
                do { return try classifyOnce(entry, checkCancellation: checkCancellation) }
                catch is FinderMetadataSelection.MetadataChanged { return false }
            }
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain {
            var info = error.userInfo
            info[NSLocalizedDescriptionKey] = "Could not read \(entry.relativePath) during the end-of-run card check: \(error.localizedDescription)"
            throw NSError(domain: error.domain, code: error.code, userInfo: info)
        }
    }

    /// Reopen every proven path, including paths absent from the final scan.
    static func changedSkippedFinderPaths(_ skipped: [FileEntry], checkCancellation: @Sendable () throws -> Void) throws -> [String] {
        try skipped.filter { try !isStillFinderViewFile($0, checkCancellation: checkCancellation) }.map(\.relativePath)
    }

    /// One open-and-classify pass. Throws cancellation, POSIX read errors and
    /// `MetadataChanged`; a vanished file is accepted and other failures answer false.
    private static func classifyOnce(_ entry: FileEntry, checkCancellation: @Sendable () throws -> Void) throws -> Bool {
        try checkCancellation()
        let fd = open(entry.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return true }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { close(fd) }
        // The size is the open file's own, not the scan's: Finder may have
        // rewritten the file since. The classifier's before/after check
        // still catches a change during the read.
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            return try FinderMetadataSelection.isFinderFile(named: entry.url.lastPathComponent, fd: fd, size: Int64(status.st_size),
                                                            checkCancellation: checkCancellation)
        } catch is CancellationError {
            throw CancellationError()
        } catch let changed as FinderMetadataSelection.MetadataChanged {
            throw changed
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain {
            throw error
        } catch {
            return false
        }
    }
}

/// Files this attempt did not write (pre-existing files proven identical and
/// reused). A reused file must never be marked or moved after a failed
/// readback: this attempt does not own it.
private actor ReusedFileKeyStore {
    private var keys: Set<String> = []
    func record(destinationIndex: Int, relativePath: String) { keys.insert("\(destinationIndex)|\(relativePath)") }
    func contains(destinationIndex: Int, relativePath: String) -> Bool { keys.contains("\(destinationIndex)|\(relativePath)") }
}

/// The exact file objects this run published, by backup and path.
private actor PublishedFileRegistry {
    private var files: [FileResultKey: DestinationWriter.PublishedFile] = [:]
    func record(_ file: DestinationWriter.PublishedFile, destinationIndex: Int, relativePath: String) {
        files[FileResultKey(sourceRelativePath: relativePath, destinationIndex: destinationIndex)] = file
    }
    func file(destinationIndex: Int, relativePath: String) -> DestinationWriter.PublishedFile? {
        files[FileResultKey(sourceRelativePath: relativePath, destinationIndex: destinationIndex)]
    }
}

/// After a checksum mismatch, make the failed file unmistakable on disk —
/// but only when the file at the final name is still byte-identical in
/// identity to the one present before readback (device, inode, size, mtime,
/// ctime all compared again inside the mark), and is the very file this run
/// published. Another app's replacement keeps its name. Read errors never
/// reach here: they throw out of verification instead of producing a mismatch. Returns
/// the URL the result row should report.
private func markedDestination(pinnedRoot: PinnedDestinationDirectory, relativePath: String,
                               identityBeforeVerify: VerifiedFileIdentity?,
                               published: DestinationWriter.PublishedFile?, originalURL: URL)
    -> (url: URL, marking: String?) {
    guard let identityBeforeVerify, let published,
          let info = (try? pinnedRoot.currentRegularFileInfo(at: relativePath)) ?? nil,
          published.isStill(info)
    else { return (originalURL, "fileChanged") }
    let identityAfterVerify = VerifiedFileIdentity(info)
    guard identityAfterVerify == identityBeforeVerify else { return (originalURL, "fileChanged") }
    let outcome: PinnedDestinationDirectory.FailedReadbackMarkOutcome
    do {
        outcome = try pinnedRoot.markFailedReadbackOutput(at: relativePath, expectedIdentity: identityAfterVerify)
    } catch {
        return (originalURL, "markingFailed")
    }
    switch outcome {
    case .marked(let markedPath):
        return (pinnedRoot.logicalRootURL.appendingPathComponent(markedPath), "marked")
    case .missing: return (originalURL, "fileMissing")
    case .identityChanged: return (originalURL, "fileChanged")
    case .markedNameOccupied: return (originalURL, "nameOccupied")
    case .exclusiveRenameUnavailable: return (originalURL, "exclusiveRenameUnavailable")
    case .markedButNotSynced(let markedPath):
        return (pinnedRoot.logicalRootURL.appendingPathComponent(markedPath), "markedButNotSynced")
    case .markedNameTooLong: return (originalURL, "nameTooLong")
    case .swappedDuringMark(let restored):
        if restored { return (originalURL, "swapped") }
        // Restore failed: the swapped-in file remains at the marked name.
        // Report that real path, never the original name.
        let components = relativePath.split(separator: "/").map(String.init)
        let markedRelative = (components.dropLast() + [(components.last ?? "") + ".bitmatch-failed"]).joined(separator: "/")
        return (pinnedRoot.logicalRootURL.appendingPathComponent(markedRelative), "swappedNotRestored")
    }
}

private actor SourceReadEvidenceStore {
    private var values: [String: DestinationWriter.SourceReadEvidence] = [:]

    func record(_ evidence: DestinationWriter.SourceReadEvidence, for relativePath: String) {
        values[relativePath] = evidence
    }

    func evidence(for relativePath: String) -> DestinationWriter.SourceReadEvidence? {
        values[relativePath]
    }
}

/// Safe multiplication that returns Int64.max on overflow (Bug 6 fix)
private func safeMultiply(_ a: Int64, _ b: Int64) -> Int64 {
    let (result, overflow) = a.multipliedReportingOverflow(by: b)
    return overflow ? Int64.max : result
}

func sourceChangeReason(initial: [FileEntry], current: [FileEntry]) -> String? {
    // Filesystem traversal produces one entry per relative path. Keep this
    // comparison non-trapping even if an unusual filesystem exposes two names
    // that Swift considers canonically equivalent.
    let before = Dictionary(initial.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
    let after = Dictionary(current.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
    guard before.count == initial.count, after.count == current.count else {
        return "The card changed during the copy: file names became ambiguous. Run it again."
    }
    let added = after.keys.filter { before[$0] == nil }.sorted()
    let removed = before.keys.filter { after[$0] == nil }.sorted()
    // An HDE clip also announces no bytes, but it is not an empty file.
    func sameFile(_ old: FileEntry, _ new: FileEntry) -> Bool {
        if old.identity == new.identity { return true }
        guard old.plannedStreamSize == nil, let before = old.identity, let after = new.identity else { return false }
        return before.isSameEmptyFile(as: after)
    }
    let changed = before.keys.filter { path in
        guard let old = before[path], let new = after[path] else { return false }
        return old.size != new.size || old.plannedStreamSize != new.plannedStreamSize || old.modificationDate != new.modificationDate
            || !sameFile(old, new) || !old.relativePath.utf8.elementsEqual(new.relativePath.utf8)
    }.sorted()
    guard !added.isEmpty || !removed.isEmpty || !changed.isEmpty else { return nil }

    func summary(_ count: Int, singular: String, plural: String, paths: [String]) -> String {
        return "\(count) \(count == 1 ? singular : plural) (\(paths.joined(separator: ", ")))"
    }
    var changes: [String] = []
    if !added.isEmpty {
        changes.append(summary(added.count, singular: "new file", plural: "new files", paths: added))
    }
    if !removed.isEmpty {
        changes.append(summary(removed.count, singular: "removed file", plural: "removed files", paths: removed))
    }
    if !changed.isEmpty {
        changes.append(summary(changed.count, singular: "changed file", plural: "changed files", paths: changed))
    }
    return "The card changed during the copy: " + changes.joined(separator: "; ") + ". Run it again."
}

/// Tells a card that went away from one that could not be read. Only the
/// second is a fault of the card, and it holds every later attempt.
private final class SourcePresence: Sendable {
    private let source: URL
    private let mountPoint: String?
    private let testAnswer: (@Sendable () -> Bool)?
    /// A read failed and the card was still there after the longer look.
    private let hasFault = Mutex(false)

    init(source: URL, testAnswer: (@Sendable () -> Bool)?) async {
        self.source = source
        self.testAnswer = testAnswer
        mountPoint = try? await BoundedBlockingExecutor.transfer.performCancellable { _ in
            HDEVolume.mount(of: source)?.path
        }
    }

    /// A read or a lookup that failed while the card is gone becomes "not
    /// connected". A card that gave different answers always says so in the
    /// detail, which tells it from the rows that 0.3.3 saved for a card that
    /// only changed.
    func explaining(_ error: any Error) async -> any Error {
        let original = error as NSError
        var info = ResultFailureReason.details(of: error)
        let reason = (info[ResultFailureReason.userInfoKey] as? String).flatMap(ResultFailureReason.init(rawValue:))
        let gaveNoAnswer = reason == .sourceReadFailed
            || (reason == .sourceUnstable && info[DestinationWriter.sourceLookupFailedKey] as? Bool == true)
        if gaveNoAnswer, await isGone() {
            info[ResultFailureReason.userInfoKey] = ResultFailureReason.sourceNotConnected.rawValue
        } else if reason == .sourceUnstable, info["BitMatchFailureDetail"] == nil {
            info["BitMatchFailureDetail"] = ResultFailureReason.sourceUnstable.rowNote
        } else {
            return error
        }
        return NSError(domain: original.domain, code: original.code, userInfo: info)
    }

    /// Reads can fail a moment before the system lists the card as gone, so
    /// look again briefly. Once is enough: a card with many unreadable files
    /// must not wait for each of them.
    private func isGone() async -> Bool {
        for attempt in 0..<4 {
            if await look() { return true }
            guard attempt < 3, !hasFault.withLock({ $0 }),
                  (try? await Task.sleep(for: .milliseconds(500))) != nil else { break }
        }
        hasFault.withLock { $0 = true }
        return false
    }

    private func look() async -> Bool {
        if let testAnswer { return testAnswer() }
        guard let mountPoint else { return false }
        let source = source
        return (try? await BoundedBlockingExecutor.transfer.performCancellable { _ in
            Self.isGone(source, from: mountPoint)
        }) ?? false
    }

    /// Without a clear answer the card counts as still there. A deleted folder
    /// on a drive that is still mounted has not gone away either.
    private static func isGone(_ source: URL, from mountPoint: String) -> Bool {
        if let mount = HDEVolume.mount(of: source) { return mount.path != mountPoint }
        if let mount = HDEVolume.mount(of: URL(fileURLWithPath: mountPoint, isDirectory: true)) { return mount.path != mountPoint }
        var info = stat()
        guard lstat(mountPoint, &info) != 0 else { return false }
        return [ENOENT, ENXIO, ENODEV].contains(errno)
    }
}

/// A source enumeration that fails (a folder could not be read) is a source
/// read failure, unless the card went away. Tag it so the saved attempt and
/// its lineage carry the reason; a cancellation stays a cancellation.
private func taggingSourceReadFailure<T>(_ presence: SourcePresence, _ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch is CancellationError {
        throw CancellationError()
    } catch let error as BoundedBlockingExecutor.ExecutorError {
        // Another drive is holding the executor: not a fault of this card.
        throw error
    } catch let error as HDEVolumeError {
        // The wrong view of the card, not a card that failed to read.
        throw error
    } catch {
        let original = error as NSError
        var info = ResultFailureReason.details(of: error)
        if info[ResultFailureReason.userInfoKey] == nil {
            info[ResultFailureReason.userInfoKey] = ResultFailureReason.sourceReadFailed.rawValue
        }
        let explained = await presence.explaining(NSError(domain: original.domain, code: original.code, userInfo: info)) as NSError
        guard explained.userInfo[ResultFailureReason.userInfoKey] as? String == ResultFailureReason.sourceNotConnected.rawValue else {
            throw explained
        }
        // This ends the run, so it is the message people see.
        var shown = explained.userInfo
        shown[NSLocalizedDescriptionKey] = "The card was disconnected before the copy finished. Reconnect it and try again."
        throw NSError(domain: explained.domain, code: explained.code, userInfo: shown)
    }
}

func completionGateError(_ message: String, reason: ResultFailureReason? = nil) -> NSError {
    var userInfo: [String: Any] = [NSLocalizedDescriptionKey: message]
    if let reason {
        userInfo[ResultFailureReason.userInfoKey] = reason.rawValue
        if reason == .destinationCheckFailed { userInfo["BitMatchFailureDetail"] = message }
        // Not the message: it can name thousands of files, and every row keeps it.
        if reason == .sourceUnstable { userInfo["BitMatchFailureDetail"] = SourceFaultLineage.cardChangedDetail }
    }
    return NSError(
        domain: "TransferPipeline",
        code: NSFileReadUnknownError,
        userInfo: userInfo
    )
}

func uniqueDestinationMetadata(_ entries: [FileEntry]) throws -> [String: FileEntry] {
    var byPath: [String: FileEntry] = [:]
    for entry in entries {
        // Some filesystems allow distinct names that Swift compares as equal.
        // Never trap or discard an entry while checking authoritative results.
        guard byPath.updateValue(entry, forKey: entry.relativePath) == nil else {
            throw completionGateError("Destination contains identical or Unicode-equivalent names. Keep the source media.")
        }
    }
    return byPath
}

/// Owns the single operation admitted by a service instance.
/// Cancellation never releases the slot; only the matching operation's exit does.
public final class ActiveOperationRegistry: Sendable {
    private struct State {
        var activeID: UUID?
        var task: Task<FileOperation, Error>?
        var cancellationRequested = false
    }

    private let state = Mutex(State())

    public init() {}

    public func reserve(_ id: UUID) -> Bool {
        state.withLock { state in
            guard state.activeID == nil else { return false }
            state = State(activeID: id)
            return true
        }
    }

    /// Attaches the run's task. A cancel that arrived before this still
    /// cancels it (I2); a task for a run that is not active is cancelled.
    public func attach(_ task: Task<FileOperation, Error>, to id: UUID) {
        let shouldCancel = state.withLock { state in
            guard state.activeID == id else { return true }
            state.task = task
            return state.cancellationRequested
        }
        if shouldCancel {
            task.cancel()
        }
    }

    public func requestCancellation() {
        let task = state.withLock { state -> Task<FileOperation, Error>? in
            guard state.activeID != nil else { return nil }
            state.cancellationRequested = true
            return state.task
        }
        task?.cancel()
    }

    public func clear(_ id: UUID) {
        state.withLock { state in
            guard state.activeID == id else { return }
            state = State()
        }
    }
}

public final class TransferPipeline: FileOperationsService, Sendable {

    private let fileSystem: any FileAccess
    private let checksumService: any ChecksumService
    /// Test seam invoked with the raw destination URL immediately before that
    /// destination is pinned. It performs no filesystem work in production
    /// (nil); tests use it to block or fail destination setup deterministically.
    private let destinationSetupHook: (@Sendable (URL) throws -> Void)?
    private let fanOutHooks: DestinationWriter.FanOutHooks?
    /// Legacy initializer choices, kept for tests and callers that fix one
    /// run's behaviour: `false` verifies each backup after its copy finishes,
    /// and a verify count is an explicit choice. The apps use `concurrency`.
    private let pipelinedVerification: Bool
    private let verificationConcurrency: Int?
    /// Read at the start of every run, so a Settings change applies to the
    /// next transfer without relaunching. The engine still reads no defaults.
    private let concurrencySettings: @Sendable () -> TransferConcurrencySettings
    private let storageMediumDetector: any StorageMediumDetecting
    /// Monotonic-time seam for work-meter publication; production uses system uptime.
    private let workProgressClock: @Sendable () -> TimeInterval
    private let activeOperations = ActiveOperationRegistry()
    private let pauseGate = PauseGate()

    public init(
        fileSystem: any FileAccess,
        checksum: any ChecksumService,
        pipelinedVerification: Bool = true,
        verificationConcurrency: Int? = nil,
        concurrency: @escaping @Sendable () -> TransferConcurrencySettings = { .automatic },
        storageMediumDetector: any StorageMediumDetecting = SystemStorageMediumDetector(),
        destinationSetupHook: (@Sendable (URL) throws -> Void)? = nil,
        fanOutHooks: DestinationWriter.FanOutHooks? = nil,
        workProgressClock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.fileSystem = fileSystem
        self.checksumService = checksum
        self.pipelinedVerification = pipelinedVerification
        self.verificationConcurrency = verificationConcurrency.flatMap { $0 > 0 ? min($0, 16) : nil }
        self.concurrencySettings = concurrency
        self.storageMediumDetector = storageMediumDetector
        self.destinationSetupHook = destinationSetupHook
        self.fanOutHooks = fanOutHooks
        self.workProgressClock = workProgressClock
    }
    
    // MARK: - FileOperationsService Protocol Implementation
    
    public func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64? = nil,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        try await performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs,
            verificationMode: verificationMode, settings: settings,
            estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, ioProgressCallback: { _ in },
            onFileResult: onFileResult
        )
    }

    public func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        ioProgressCallback: @escaping IOProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        let operationID = UUID()
        guard activeOperations.reserve(operationID) else {
            throw FileOperationError.operationAlreadyInProgress
        }
        defer { activeOperations.clear(operationID) }

        // A pause left over from an earlier run never holds this one (I5).
        pauseGate.resume()
        
        let operation = FileOperation(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            startTime: Date(),
            endTime: nil,
            results: [],
            verificationMode: verificationMode,
            settings: settings,
            estimatedTotalBytes: estimatedTotalBytes
        )
        
        if let runID = TransferDiagnostics.runID {
            SharedLogger.correlatePipeline(run: runID, pipeline: operation.id)
        }
        // The run's gate reaches every read below it, including the verify
        // tasks it starts, and nothing outside it (I9).
        let operationTask = Task { [pauseGate] in
            try await PauseGate.$current.withValue(pauseGate) {
                try await executeOperation(operation, progressCallback: progressCallback,
                                           ioProgressCallback: ioProgressCallback, onFileResult: onFileResult)
            }
        }
        activeOperations.attach(operationTask, to: operationID)

        return try await withTaskCancellationHandler {
            try await operationTask.value
        } onCancel: {
            operationTask.cancel()
        }
    }
    
#if DEBUG
    /// Screenshot/demo seam (`-BitMatchDemoSlow`): runs one operation with
    /// per-call fan-out hooks through a scoped pipeline, so the shared
    /// pipeline's hooks stay untouched and every non-demo operation keeps
    /// passing none. Compiled out of Release.
    public func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        ioProgressCallback: @escaping IOProgressCallback = { _ in },
        onFileResult: FileResultCallback?,
        fanOutHooks: DestinationWriter.FanOutHooks?
    ) async throws -> FileOperation {
        let scoped = TransferPipeline(
            fileSystem: fileSystem,
            checksum: checksumService,
            pipelinedVerification: pipelinedVerification,
            verificationConcurrency: verificationConcurrency,
            concurrency: concurrencySettings,
            storageMediumDetector: storageMediumDetector,
            destinationSetupHook: destinationSetupHook,
            fanOutHooks: fanOutHooks ?? self.fanOutHooks,
            workProgressClock: workProgressClock
        )
        return try await scoped.performFileOperation(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            verificationMode: verificationMode,
            settings: settings,
            estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback,
            ioProgressCallback: ioProgressCallback,
            onFileResult: onFileResult
        )
    }
#endif

    public func cancelOperation() {
        activeOperations.requestCancellation()
    }
    
    public func pauseOperation() async {
        pauseGate.pause()
    }

    public func resumeOperation() async {
        pauseGate.resume()
    }

    /// One-time re-copy after a failed readback: copy the single file to the
    /// one failed destination again and verify it again. The initial failure
    /// stays on the result (marking outcome preserved); success is claimed
    /// only when the re-copy itself verifies. A changed source simply fails
    /// the second verification — it is never silently trusted.
    private func attemptRecopyAfterFailedReadback(
        source: URL, destination: URL, relativePath: String, fileSize: Int64,
        destinationIndex: Int, pinnedRoot: PinnedDestinationDirectory,
        verificationMode: VerificationMode, sourceRoot: URL,
        mismatch: FileOperationResult, onFileResult: FileResultCallback?,
        sourceReadEvidence: DestinationWriter.SourceReadEvidence?,
        hooks: DestinationWriter.FanOutHooks?,
        onIOBytes: DestinationWriter.IOByteCallback?
    ) async throws -> FileOperationResult {
        let started = Date()
        var published: DestinationWriter.PublishedFile?
        do {
            try Task.checkCancellation()
            let recopied = try await DestinationWriter.recopyMarkedFile(
                from: source, sourceRoot: sourceRoot, relativePath: relativePath,
                destination: .init(index: destinationIndex, root: pinnedRoot),
                verificationMode: verificationMode, checksumService: checksumService,
                pauseCheck: { try await self.waitIfPaused() }, firstCardRead: sourceReadEvidence,
                hooks: hooks, onIOBytes: onIOBytes)
            published = recopied.file
            let identityBeforeVerify = (try? pinnedRoot.currentRegularFileIdentity(at: relativePath)) ?? nil
            if recopied.cardChanged {
                // Nothing the backup says now can settle which read was right.
                let marked = markedDestination(
                    pinnedRoot: pinnedRoot, relativePath: relativePath,
                    identityBeforeVerify: identityBeforeVerify, published: published, originalURL: destination)
                return FileOperationResult(
                    sourceURL: source, destinationURL: marked.url, success: false,
                    error: DestinationWriter.sourceChangedError(), fileSize: fileSize,
                    verificationResult: nil, processingTime: Date().timeIntervalSince(started),
                    failedOutputMarking: marked.marking, recopyOutcome: "stillFailed")
            }
            let checked = try await DestinationWriter.verifyPinnedDestinationFileAndInspectClip(
                source: source, pinnedRoot: pinnedRoot, relativePath: relativePath,
                verificationMode: verificationMode, checksumService: checksumService,
                clipURL: destination, sourceReadEvidence: sourceReadEvidence,
                destinationIndex: destinationIndex, hooks: hooks, onIOBytes: onIOBytes
            )
            if checked.verification.matches {
                return FileOperationResult(
                    sourceURL: source, destinationURL: destination, success: true, error: nil,
                    fileSize: fileSize, verificationResult: checked.verification,
                    processingTime: Date().timeIntervalSince(started),
                    clipIntegrity: checked.clipIntegrity,
                    failedOutputMarking: "marked", recopyOutcome: "recovered")
            }
            let marked = markedDestination(
                pinnedRoot: pinnedRoot, relativePath: relativePath,
                identityBeforeVerify: identityBeforeVerify, published: published, originalURL: destination)
            return FileOperationResult(
                sourceURL: source, destinationURL: marked.url, success: false, error: nil,
                fileSize: fileSize, verificationResult: checked.verification,
                processingTime: Date().timeIntervalSince(started),
                clipIntegrity: checked.clipIntegrity,
                failedOutputMarking: marked.marking, recopyOutcome: "stillFailed")
        } catch is CancellationError {
            // Neither verification path will reach its normal result callback.
            // Preserve the original marked readback failure for the interrupted
            // attempt, without counting a second result on successful re-copy.
            await onFileResult?(mismatch)
            throw CancellationError()
        } catch {
            // Before publication the only file this attempt can vouch
            // for is the marked first copy. Preserve the underlying error.
            return FileOperationResult(
                sourceURL: source, destinationURL: published != nil ? destination : mismatch.destinationURL,
                success: false, error: error, fileSize: fileSize,
                verificationResult: nil, processingTime: Date().timeIntervalSince(started),
                failedOutputMarking: "marked", recopyOutcome: "stillFailed")
        }
    }

    private func waitIfPaused() async throws {
        try await pauseGate.wait()
    }

    // MARK: - Private Implementation

    /// Bytes the copy will not write to this backup, because a regular file of
    /// the planned size already has the planned name. The copy either proves
    /// such a file matches or fails its row; it never writes over it. Anything
    /// that cannot be read counts as missing. Nothing is created or followed.
    private static func bytesAlreadyOnBackup(
        _ files: [FileEntry], source: URL, destination: URL, at index: Int,
        settings: CameraLabelSettings, checkCancellation: () throws -> Void
    ) throws -> Int64 {
        guard let root = try? PinnedDestinationDirectory.open(
            destination: destination,
            rootComponents: SafetyValidator.destinationRootComponents(source: source, settings: settings),
            createMissing: false
        ) else { return 0 }
        if let reservation = settings.outputReservation {
            guard (try? reservation.verify(root, at: index)) != nil else { return 0 }
        }
        var bytes: Int64 = 0
        for file in files where file.size > 0 {
            try checkCancellation()
            guard let info = (try? root.currentRegularFileInfo(at: file.relativePath)) ?? nil,
                  Int64(info.st_size) == file.size else { continue }
            bytes += file.size
        }
        return bytes
    }

    private func executeOperation(
        _ operation: FileOperation,
        progressCallback: @escaping ProgressCallback,
        ioProgressCallback: @escaping IOProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        
        // Step 1: Validate access to all URLs
        progressCallback(OperationProgress(
            overallProgress: 0.0,
            currentFile: nil,
            filesProcessed: 0,
            totalFiles: 0,
            currentStage: .preparing,
            speed: nil))

        let pauseGate = self.pauseGate
        let didStartSourceScope = fileSystem.startAccessing(url: operation.sourceURL)
        var destinationScopes: [URL: Bool] = [:]
        for destinationURL in operation.destinationURLs {
            destinationScopes[destinationURL] = fileSystem.startAccessing(url: destinationURL)
        }
        defer {
            if didStartSourceScope { fileSystem.stopAccessing(url: operation.sourceURL) }
            for (url, didStart) in destinationScopes where didStart {
                fileSystem.stopAccessing(url: url)
            }
        }

        SharedLogger.debug("Validating access to source: \(operation.sourceURL.path)", category: .transfer)
        guard await fileSystem.validateFileAccess(url: operation.sourceURL) else {
            throw BitMatchError.fileAccessDenied(operation.sourceURL)
        }
        
        for destinationURL in operation.destinationURLs {
            SharedLogger.debug("Validating access to destination: \(destinationURL.path)", category: .transfer)
            guard await fileSystem.validateFileAccess(url: destinationURL) else {
                throw FileOperationError.destinationNotWritable(destinationURL.path)
            }
        }

        // Step 2: Build one fail-closed source manifest before safety validation.
        SharedLogger.debug("Prep: enumerating source manifest at \(operation.sourceURL.path)", category: .transfer)
        // Enumeration can block on a stalled card, so it runs on the
        // engine's transfer executor, not a cooperative thread. Cancelling
        // this task settles the caller only; the executor keeps its slot
        // until the enumeration actually returns.
        // The job takes its own security scope: a cancelled caller runs the
        // outer defer at once, while this enumeration may still be running.
        let sourceURL = operation.sourceURL
        let fileSystem = self.fileSystem
        let sourcePresence = await SourcePresence(source: sourceURL, testAnswer: fanOutHooks?.sourceIsGone)
        let sourceEnumeration = try await taggingSourceReadFailure(sourcePresence) {
            try await BoundedBlockingExecutor.transfer.performCancellable { check in
                let scoped = fileSystem.startAccessing(url: sourceURL)
                defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                return try CardSource.enumerateSource(base: sourceURL, copiesHDE: operation.settings.copiesHDE, checkCancellation: check)
            }
        }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        // This reads the card's own record, so it can block like the scan
        // above and runs the same way. What it finds after a stop is saved
        // only while the journal still has this run as running.
        let sourceConcern: String?
        if let review = operation.settings.reviewSource {
            sourceConcern = try await BoundedBlockingExecutor.transfer.performCancellable { _ in
                let scoped = fileSystem.startAccessing(url: sourceURL)
                defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                return try review(sourceEnumeration)
            }
        } else {
            sourceConcern = nil
        }
        try Task.checkCancellation()
        #endif
        let completeSourceManifest = sourceEnumeration.files
        // Each of these clips gets one read, shared by every backup. The other
        // modes need a second one, or trust the size.
        let streams = Set(completeSourceManifest.filter { $0.plannedStreamSize != nil }.map(\.relativePath))
        guard streams.isEmpty || operation.verificationMode == .standard else { throw HDEVolumeError(.needsStandard) }
        #if !(BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        // This build has nowhere to say that the card must be kept.
        guard streams.isEmpty else { throw HDEVolumeError() }
        #endif
        // Links, pipes, sockets and devices on the card are never copied. Each
        // gets a failed row per backup below, so the verdict cannot say the
        // whole card is backed up while something on it was never mentioned.
        let unsupportedEntries = sourceEnumeration.unsupported
        if !unsupportedEntries.isEmpty {
            SharedLogger.info("Source holds entries BitMatch does not copy: \(Self.describe(unsupportedEntries))", category: .transfer)
        }
        // Validate these captured paths before exclusions or String-keyed maps.
        // A later live scan cannot prove this manifest has unambiguous names.
        // Entries BitMatch does not copy take part: a link whose name is only
        // a normalisation away from a real file must refuse the run, not share
        // its row.
        try SafetyValidator.validatePortableRelativePaths(
            completeSourceManifest.map(\.relativePath) + unsupportedEntries.map(\.relativePath))
        // Finder view files (`.DS_Store`) proven by their Bud1 header are
        // skipped when the setting is on: Finder rewrites them whenever a
        // folder is browsed, so copying them only invites a false failure.
        // Reading each header can block on a stalled card, so it runs on the
        // transfer executor under its own security scope, as the final
        // check's recheck does.
        // A `.DS_Store` that cannot be classified (gone or
        // unreadable since the scan) is not proven, so it is ordinary data:
        // it is copied like any file and fails, if it must, as its own row.
        // Repeated changes while reading instead stop the run before copying.
        let skipped: [FileEntry]
        if operation.settings.skipFinderViewFiles {
            let run = TransferDiagnostics.runID ?? operation.id
            skipped = try await BoundedBlockingExecutor.transfer.performCancellable { [fileSystem] check in
                let scoped = fileSystem.startAccessing(url: sourceURL)
                defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                return try FinderMetadataSelection.skipped(in: completeSourceManifest, checkCancellation: check,
                                                           onUnclassified: { _, error in
                    let nsError = error as NSError
                    SharedLogger.transferEvent(.finderMetadataUnclassified, run: run,
                                               code: nsError.domain == NSPOSIXErrorDomain ? nsError.code : -1)
                })
            }
        } else {
            skipped = []
        }
        if !skipped.isEmpty {
            SharedLogger.transferEvent(.finderMetadataSkipped, run: TransferDiagnostics.runID ?? operation.id, code: skipped.count)
        }
        let skippedPaths = Set(skipped.map(\.relativePath))
        let excluded = try AppleDoubleSelection.excluded(in: completeSourceManifest, reviewedPaths: operation.settings.excludedAppleDoublePaths,
                                                         skipped: skippedPaths)
        if !excluded.isEmpty {
            SharedLogger.transferEvent(.appleDoubleExcluded, run: TransferDiagnostics.runID ?? operation.id, code: excluded.count)
        }
        let excludedPaths = Set(excluded.map(\.relativePath))
        let sourceManifest = excluded.isEmpty && skipped.isEmpty ? completeSourceManifest
            : completeSourceManifest.filter { !excludedPaths.contains($0.relativePath) && !skippedPaths.contains($0.relativePath) }
        guard !sourceManifest.isEmpty else {
            if !excluded.isEmpty || !skipped.isEmpty || !unsupportedEntries.isEmpty {
                var parts: [String] = []
                if !excluded.isEmpty { parts.append("\(excluded.count) AppleDouble \(excluded.count == 1 ? "file" : "files") excluded") }
                if !skipped.isEmpty { parts.append("\(skipped.count) Finder view \(skipped.count == 1 ? "file" : "files") (.DS_Store) skipped") }
                if !unsupportedEntries.isEmpty { parts.append("\(Self.describe(unsupportedEntries)) BitMatch does not copy") }
                throw FileOperationError.unsafeOperation("No files remain to copy: " + parts.joined(separator: " and ") + ". Nothing was copied; keep the source.")
            }
            throw FileOperationError.unsafeOperation("Source folder is empty. Choose a source that contains files.")
        }
        let sourceFingerprint = SourceFingerprint.make(completeSourceManifest, unsupported: unsupportedEntries)
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        if let expected = operation.settings.recoveryFingerprint {
            guard expected == sourceFingerprint, operation.settings.readPrefix != nil,
                  operation.settings.offloadBuffering == .ordinary, operation.verificationMode == .standard else {
                throw FileOperationError.unsafeOperation("The card or recovery settings changed. Keep the original and start a new transfer.")
            }
        }
        #endif
        let manifestURLByRelativePath = Dictionary(
            sourceManifest.map { ($0.relativePath, $0.url) },
            uniquingKeysWith: { first, _ in first }
        )
        let manifestSizeByRelativePath = Dictionary(
            sourceManifest.map { ($0.relativePath, $0.size) },
            uniquingKeysWith: { first, _ in first }
        )
        let manifestBytes = try sourceManifest.reduce(Int64(0)) { total, entry in
            let (sum, overflow) = total.addingReportingOverflow(entry.plannedSize)
            guard !overflow else {
                throw FileOperationError.unsafeOperation("Source size exceeds the supported range")
            }
            return sum
        }

        try SafetyValidator.validateResolvedDestinationRoots(
            source: operation.sourceURL,
            destinations: operation.destinationURLs,
            settings: operation.settings
        )

        try await SafetyValidator.performSafetyChecks(
            source: operation.sourceURL,
            destinations: operation.destinationURLs,
            sourceSizeBytes: manifestBytes,
            bytesAlreadyOnBackup: { index in
                // Quick never reuses a file, so it asks for the whole card.
                guard operation.verificationMode != .quick else { return 0 }
                let destination = operation.destinationURLs[index]
                return try await BoundedBlockingExecutor.transfer.performCancellable { check in
                    let scoped = fileSystem.startAccessing(url: destination)
                    defer { if scoped { fileSystem.stopAccessing(url: destination) } }
                    return try Self.bytesAlreadyOnBackup(
                        sourceManifest, source: operation.sourceURL, destination: destination,
                        at: index, settings: operation.settings, checkCancellation: check)
                }
            }
        )

        let perSourceFileCount = sourceManifest.count
        let totalFiles = perSourceFileCount * operation.destinationURLs.count
        SharedLogger.debug("Prep: source files=\(perSourceFileCount), destinations=\(operation.destinationURLs.count), planned total rows=\(totalFiles)", category: .transfer)
        let destinationCount = operation.destinationURLs.count
        // Perf 2: time-based throttle on progress callbacks (500ms)
        let ledger = RunLedger(destinationCount: destinationCount, filesPerDestination: perSourceFileCount, throttle: 0.5)
        let ioMeter = TransferIOMeter(destinationCount: destinationCount)
        let writeClocks = destinationCount > 1 && operation.verificationMode != .quick
            ? (0..<destinationCount).map { _ in BackupWriteClock() } : []
        // Retain an exclusion row for every source/destination pair before any
        // copying, so cancellation and saved history keep the selected scope.
        for (index, destination) in operation.destinationURLs.enumerated() {
            let root = try SafetyValidator.resolvedDestinationRootChecked(source: operation.sourceURL, destination: destination, settings: operation.settings)
            for entry in excluded {
                var row = FileOperationResult(sourceURL: entry.url, destinationURL: root.appendingPathComponent(entry.relativePath),
                    success: false, error: nil, fileSize: entry.size, verificationResult: nil, processingTime: 0)
                row.excludedAppleDouble = true
                await ledger.record(row, relativePath: entry.relativePath, destination: index)
                await onFileResult?(row)
            }
            for entry in skipped {
                var row = FileOperationResult(sourceURL: entry.url, destinationURL: root.appendingPathComponent(entry.relativePath),
                    success: false, error: nil, fileSize: entry.size, verificationResult: nil, processingTime: 0)
                row.skippedFinderMetadata = true
                await ledger.record(row, relativePath: entry.relativePath, destination: index)
                await onFileResult?(row)
            }
            for entry in unsupportedEntries {
                let row = FileOperationResult(sourceURL: entry.url, destinationURL: root.appendingPathComponent(entry.relativePath),
                    success: false, error: Self.unsupportedEntryError(entry.kind), fileSize: 0, verificationResult: nil, processingTime: 0)
                await ledger.record(row, relativePath: entry.relativePath, destination: index)
                await onFileResult?(row)
            }
        }
        
        // Free space was checked once, above, by SafetyValidator: the
        // measured source plus 1 GB, the rule Setup shows.

        // Step 3: Copy files to each destination
        let startTime = Date()
        // Workers: the user's choice, or Auto decided from the storage in this
        // run. The legacy initializer parameters count as explicit choices.
        var concurrencyChoice = concurrencySettings()
        if !pipelinedVerification { concurrencyChoice.verifyWhileCopying = false }
        if let verificationConcurrency { concurrencyChoice.verifyWorkers = verificationConcurrency }
        // Perf 5: pipelined verification on by default for checksum/byte-compare modes; user can disable
        let shouldPipelineVerify = operation.verificationMode != .quick
            && concurrencyChoice.verifyWhileCopying
        // Disk Arbitration and IOKit are synchronous IPC; a slow or stalled
        // volume must not hold a cooperative thread. One job for both lookups.
        let explicitVerifyWorkers = concurrencyChoice.verifyWorkers != nil
        let (storageMedia, verifyLaneKeys): ([StorageMediumKind], [String]) = try await BoundedBlockingExecutor.transfer.performCancellable { [storageMediumDetector] _ in
            let media = ([operation.sourceURL] + operation.destinationURLs).map { storageMediumDetector.mediumKind(for: $0) }
            guard shouldPipelineVerify else { return (media, operation.destinationURLs.map { _ in "none" }) }
            // Thorough and Paranoid reread the card for every backup, so lanes
            // on a spinning card would seek between files there: one lane then.
            // Most card readers report no medium type, so an unknown card
            // keeps Auto's per-drive lanes (Auto's pool is already split
            // across them); only an explicit verify count, the remedy for a
            // thrashing drive, means one card reread at a time there.
            if operation.verificationMode.rereadsSource,
               media.first == .rotational || (media.first == .unknown && explicitVerifyWorkers) {
                return (media, operation.destinationURLs.map { _ in "source" })
            }
            return (media, Self.verifyLaneKeys(for: operation.destinationURLs, detector: storageMediumDetector))
        }
        let verifyLanes = shouldPipelineVerify ? max(1, Set(verifyLaneKeys).count) : 1
        let concurrencyPlan = TransferConcurrencyPlan.resolve(
            settings: concurrencyChoice, media: storageMedia,
            processorCount: ProcessInfo.processInfo.activeProcessorCount,
            verifyLanes: verifyLanes)
        let verifyConcurrency = concurrencyPlan.verifyWorkers
        let diagnosticRun = TransferDiagnostics.runID ?? operation.id
        SharedLogger.verifyConfiguration(run: diagnosticRun, concurrency: shouldPipelineVerify ? verifyConcurrency : 1)
        let fileOrdinals = Dictionary(uniqueKeysWithValues: sourceManifest.enumerated().map { ($0.element.relativePath, $0.offset + 1) })

        // Progress uses one stable per-file byte-work plan. Copied-byte
        // telemetry below remains actual selected copy/reuse coverage only.
        let workMeter = TransferWorkMeter(files: sourceManifest, destinationCount: destinationCount,
                                          mode: operation.verificationMode)
        let progressEmission = Mutex<RunLedger.Snapshot?>(nil)
        // An empty card folder each backup could not make, by destination.
        let missingEmptyFolders = Mutex<[Int: String]>([:])
        let emitProgress: @Sendable (ProgressStage, String?, RunLedger.Snapshot?, Date, Double?) -> Void = {
            stage, file, incoming, now, _ in
            // Serialize callbacks, not merely counter updates: independent
            // copy and verify tasks must not publish an older percentage last.
            progressEmission.withLock { cached in
                if let incoming {
                    if let previous = cached {
                        cached = RunLedger.Snapshot(filesCopied: max(previous.filesCopied, incoming.filesCopied),
                            bytesCopied: max(previous.bytesCopied, incoming.bytesCopied),
                            filesVerified: max(previous.filesVerified, incoming.filesVerified),
                            reusedCopies: max(previous.reusedCopies, incoming.reusedCopies),
                            perDestinationTotals: incoming.perDestinationTotals,
                            perDestinationCompleted: zip(previous.perDestinationCompleted, incoming.perDestinationCompleted).map { max($0, $1) },
                            perDestinationFailed: zip(previous.perDestinationFailed, incoming.perDestinationFailed).map { max($0, $1) })
                    } else { cached = incoming }
                }
                guard let snapshot = cached else { return }
                let work = workMeter.snapshot()
                let elapsed = now.timeIntervalSince(startTime)
                let speed = elapsed > 0 ? Double(snapshot.bytesCopied) / elapsed : nil
                let activeStage: ProgressStage = stage == .completed ? .completed
                    : (snapshot.filesCopied >= totalFiles && operation.verificationMode != .quick ? .verifying : .copying)
                progressCallback(OperationProgress(
                    overallProgress: work.fraction,
                    currentFile: file,
                    filesProcessed: snapshot.filesCopied,
                    totalFiles: totalFiles,
                    currentStage: activeStage,
                    speed: speed,
                    elapsedTime: elapsed,
                    averageSpeed: speed,
                    peakSpeed: nil,
                    bytesProcessed: snapshot.bytesCopied,
                    totalBytes: manifestBytes,
                    stageProgress: nil,
                    reusedCopies: snapshot.reusedCopies,
                    perDestinationTotals: snapshot.perDestinationTotals,
                    perDestinationCompleted: snapshot.perDestinationCompleted,
                    workBytesProcessed: work.completed, totalWorkBytes: work.total,
                    perDestinationProgress: work.perDestination,
                    perDestinationFailed: snapshot.perDestinationFailed
                ))
            }
        }
        let onIOBytes: DestinationWriter.IOByteCallback = { [workProgressClock = self.workProgressClock] index, path, phase, bytes, duration, ended in
            if let snapshot = ioMeter.record(destination: index, phase: phase,
                                             bytes: bytes, duration: duration, now: ended) {
                ioProgressCallback(snapshot)
            }
            if workMeter.record(path: path, destination: index, phase: phase, bytes: bytes, now: workProgressClock()) {
                emitProgress(.copying, nil, nil, Date(), nil)
            }
        }
        defer { ioProgressCallback(ioMeter.finalSnapshot()) }

        let sourceFileURLs = sourceManifest.map(\.url)
        let sourceReadEvidence = SourceReadEvidenceStore()
        let reusedFileKeys = ReusedFileKeyStore()
        let publishedFiles = PublishedFileRegistry()
        var pinnedDestinations = Array<PinnedDestinationDirectory?>(
            repeating: nil,
            count: destinationCount
        )

        // One verify, recorded whatever happens except cancellation.
        let verify: @Sendable (VerifyJob) async throws -> Void = { job in
            let verificationStarted = Date()
            var diagnosticOutcome: SharedLogger.VerifyOutcome = .failed
            SharedLogger.verifyEvent(.verifyStarted, run: diagnosticRun, ordinal: job.ordinal,
                                     destinationIndex: job.destinationIndex, bytes: 0, totalBytes: job.fileSize)
            defer {
                SharedLogger.verifyEvent(.verifyFinished, run: diagnosticRun, ordinal: job.ordinal,
                                         destinationIndex: job.destinationIndex, bytes: (diagnosticOutcome == .matched || diagnosticOutcome == .mismatched) ? job.fileSize : nil, totalBytes: job.fileSize, outcome: diagnosticOutcome)
            }
            do {
                try Task.checkCancellation()
                try await self.waitIfPaused()
                let identityBeforeVerify = (try? job.pinnedRoot.currentRegularFileIdentity(at: job.relativePath)) ?? nil
                let checked = try await TransferDiagnostics.$runID.withValue(diagnosticRun) {
                    try await TransferDiagnostics.$verifyOrdinal.withValue(job.ordinal) {
                        try await DestinationWriter.verifyPinnedDestinationFileAndInspectClip(
                            source: job.source,
                            pinnedRoot: job.pinnedRoot,
                            relativePath: job.relativePath,
                            verificationMode: operation.verificationMode,
                            checksumService: self.checksumService,
                            clipURL: job.destination,
                            sourceReadEvidence: job.sourceReadEvidence,
                            destinationIndex: job.destinationIndex,
                            hooks: self.fanOutHooks,
                            onIOBytes: onIOBytes
                        )
                    }
                }
                diagnosticOutcome = checked.verification.matches ? .matched : .mismatched
                if checked.verification.matches { workMeter.verified(path: job.relativePath, destination: job.destinationIndex) }
                let verificationResult = checked.verification
                var effectiveDestination = job.destination
                var failedOutputMarking: String?
                if !verificationResult.matches,
                   await !reusedFileKeys.contains(destinationIndex: job.destinationIndex, relativePath: job.relativePath) {
                    let marked = markedDestination(
                        pinnedRoot: job.pinnedRoot, relativePath: job.relativePath,
                        identityBeforeVerify: identityBeforeVerify,
                        published: await publishedFiles.file(destinationIndex: job.destinationIndex, relativePath: job.relativePath),
                        originalURL: job.destination)
                    effectiveDestination = marked.url
                    failedOutputMarking = marked.marking
                }
                var verified = FileOperationResult(
                    sourceURL: job.source,
                    destinationURL: effectiveDestination,
                    success: verificationResult.matches,
                    error: nil,
                    fileSize: job.fileSize,
                    verificationResult: verificationResult,
                    processingTime: Date().timeIntervalSince(verificationStarted),
                    clipIntegrity: checked.clipIntegrity,
                    failedOutputMarking: failedOutputMarking
                )
                // Another read of a stream would be another encoding.
                if failedOutputMarking == "marked", !streams.contains(job.relativePath) {
                    verified = try await self.attemptRecopyAfterFailedReadback(
                        source: job.source, destination: job.destination, relativePath: job.relativePath,
                        fileSize: job.fileSize, destinationIndex: job.destinationIndex, pinnedRoot: job.pinnedRoot,
                        verificationMode: operation.verificationMode, sourceRoot: operation.sourceURL,
                        mismatch: verified, onFileResult: onFileResult,
                        sourceReadEvidence: job.sourceReadEvidence, hooks: self.fanOutHooks, onIOBytes: onIOBytes)
                    if verified.success { workMeter.verified(path: job.relativePath, destination: job.destinationIndex) }
                }
                let event = await ledger.recordVerify(
                    verified,
                    relativePath: job.relativePath,
                    destination: job.destinationIndex,
                    now: Date()
                )
                if event.emit {
                    emitProgress(
                        .verifying, job.source.lastPathComponent, event.snapshot, Date(),
                        Double(event.snapshot.filesVerified) / Double(max(1, totalFiles))
                    )
                }
                await onFileResult?(verified)
                // A difference found just before a stop is recorded above;
                // the stop itself must still reach the run.
                try Task.checkCancellation()
            } catch is CancellationError {
                diagnosticOutcome = .cancelled
                // Propagate interruption even when a verifier throws it without
                // cancelling its parent task. Never silently drop that outcome.
                throw CancellationError()
            } catch {
                let failure = FileOperationResult(
                    sourceURL: job.source,
                    destinationURL: job.destination,
                    success: false,
                    error: await sourcePresence.explaining(verifyReadbackError(error)),
                    fileSize: job.fileSize,
                    verificationResult: nil,
                    processingTime: Date().timeIntervalSince(verificationStarted)
                )
                await ledger.recordVerifyFailure(
                    failure,
                    relativePath: job.relativePath,
                    destination: job.destinationIndex
                )
                await onFileResult?(failure)
            }
        }

        // Copies hand verify jobs to one lane per backup drive. Each lane keeps
        // at most `verifyConcurrency` verifies in flight, so a backup verifies
        // while the next one copies, two backups read back side by side, and a
        // spinning drive still reads its own files in order (GitHub #92). Two
        // backups on one volume share a lane. The streams never drop a job.
        // Every verify is a child of this group: however the run ends, it
        // cannot return while one is still running (I3).
        let laneKeys = verifyLaneKeys
        var laneStreams: [String: AsyncStream<VerifyJob>] = [:]
        var laneSubmitters: [String: AsyncStream<VerifyJob>.Continuation] = [:]
        for key in Set(laneKeys) {
            let (stream, continuation) = AsyncStream<VerifyJob>.makeStream()
            laneStreams[key] = stream
            laneSubmitters[key] = continuation
        }
        let submitVerify: @Sendable (VerifyJob) -> Void = { [laneSubmitters] job in
            laneSubmitters[laneKeys[job.destinationIndex]]?.yield(job)
        }
        let verifyLimiter = VerifyConcurrencyLimiter(limit: TransferConcurrencyPlan.maximumWorkers)
        let recordedConcurrency = try await withThrowingTaskGroup(of: Void.self, returning: TransferConcurrencyPlan.self) { run in
            // Close the job streams however the copy loop exits, so no lane
            // waits on a stream nobody will finish. (The group's cancellation
            // also ends them; this does not rely on that.)
            defer { for continuation in laneSubmitters.values { continuation.finish() } }
            if shouldPipelineVerify {
                for lane in laneStreams.values {
                    run.addTask {
                        try await withThrowingTaskGroup(of: Void.self) { verifiers in
                            var inFlight = 0
                            for await job in lane {
                                if inFlight >= verifyConcurrency {
                                    try await verifiers.next()
                                    inFlight -= 1
                                }
                                verifiers.addTask { try await verifyLimiter.withPermit { try await verify(job) } }
                                inFlight += 1
                            }
                            try await verifiers.waitForAll()
                        }
                    }
                }
            }

            let rootComponents = SafetyValidator.destinationRootComponents(
                source: operation.sourceURL,
                settings: operation.settings
            )
            for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
                do {
                    _ = try SafetyValidator.resolvedDestinationRootChecked(
                        source: operation.sourceURL,
                        destination: destinationURL,
                        settings: operation.settings
                    )
                    // No pathname-based write happens here: PinnedDestinationDirectory.open
                    // creates every recipe component descriptor-relative with O_NOFOLLOW.
                    try Task.checkCancellation()
                    try destinationSetupHook?(destinationURL)
                    let forceDirect = fanOutHooks?.forceDirectFinalPublication?(destIndex) == true
                    let directory = try PinnedDestinationDirectory.open(
                        destination: destinationURL,
                        rootComponents: rootComponents,
                        createMissing: operation.settings.outputReservation == nil,
                        forceDirectFinalPublication: forceDirect,
                        beforeDirectorySync: { try self.fanOutHooks?.beforeDirectorySync?(destIndex) }
                    )
                    try operation.settings.outputReservation?.verify(directory, at: destIndex)
                    pinnedDestinations[destIndex] = directory
                } catch let error as FileOperationError {
                    // A safety-policy rejection (e.g. a symlink substituted into
                    // the destination path) is a fail-closed signal, not a
                    // per-destination access problem -- surface it as before so
                    // the whole operation aborts rather than silently treating
                    // the attack as "this destination is unavailable".
                    throw error
                } catch is CancellationError {
                    // Cancellation is never "this destination failed": it must not
                    // fabricate failure rows or move on to the next destination.
                    throw CancellationError()
                } catch {
                    // A single inaccessible destination (e.g. permission denied,
                    // volume ejected) must not abort the whole multi-destination
                    // transfer. Report every planned file for this destination as
                    // failed and move on to the next one.
                    SharedLogger.error("Unable to open destination #\(destIndex + 1): \(error.localizedDescription)", category: .transfer)
                    let failure = ResultFailureReason.taggingBackupFault(error)
                    let fallbackRoot = SafetyValidator.resolvedDestinationRoot(
                        source: operation.sourceURL,
                        destination: destinationURL,
                        settings: operation.settings
                    )
                    for entry in sourceManifest {
                        let result = FileOperationResult(
                            sourceURL: entry.url,
                            destinationURL: fallbackRoot.appendingPathComponent(entry.relativePath),
                            success: false,
                            error: failure,
                            fileSize: entry.size,
                            verificationResult: nil,
                            processingTime: 0
                        )
                        await ledger.recordCopyFailure(
                            result,
                            relativePath: entry.relativePath,
                            destination: destIndex
                        )
                        await onFileResult?(result)
                    }
                    continue
                }
            }

            // Fan-out: every pinned destination was opened above. Each source
            // file is read once and written to every destination's temp file
            // (per-destination isolation); independent readback verification
            // below is unchanged.
            let pinnedByIndex: [Int: PinnedDestinationDirectory] = Dictionary(
                uniqueKeysWithValues: pinnedDestinations.enumerated().compactMap { index, pinned in
                    pinned.map { (index, $0) }
                }
            )
            let fanOutDestinations = pinnedByIndex
                .map { DestinationWriter.FanOutDestination(index: $0.key, root: $0.value,
                    clock: writeClocks.isEmpty ? nil : writeClocks[$0.key]) }
                .sorted { $0.index < $1.index }
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            // Select the policy and its worker limit together. A backup that
            // failed to open leaves the surviving writers on ordinary copying.
            let requested = operation.settings.offloadBuffering
            let relayAvailable = requested != .cascade
                || (shouldPipelineVerify && pinnedByIndex[0]?.supportsLocalRelay == true)
            let buffering: OffloadBuffering = relayAvailable && fanOutDestinations.count == destinationCount
                ? operation.settings.offloadBuffering.eligible(mode: operation.verificationMode, destinations: destinationCount)
                : .ordinary
            #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
            let independent = fanOutHooks?.useIndependentWriters == true
            if let hooks = fanOutHooks, hooks.readCheckpoint != nil || hooks.saveCheckpoint != nil {
                guard hooks.checkpointStride > 0, !hooks.useVerifiedRelay, !hooks.readAheadLab,
                      hooks.experimentalWindow == nil, hooks.buffering == .ordinary, buffering == .ordinary,
                      operation.verificationMode == .standard, hooks.readCheckpoint == nil || !independent else {
                    throw FileOperationError.unsafeOperation("Invalid partial recovery setup.")
                }
            }
            if independent {
                guard buffering == .ordinary, fanOutHooks?.buffering == .ordinary,
                      fanOutHooks?.experimentalWindow == nil, fanOutHooks?.readAheadLab == false,
                      operation.verificationMode == .standard, destinationCount >= 2,
                      fanOutDestinations.count == destinationCount else {
                    throw FileOperationError.unsafeOperation("Invalid independent queue setup.")
                }
            }
            let copyWorkers = (independent ? OffloadBuffering.adaptive : buffering).copyWorkers(concurrencyPlan.copyWorkers)
            #else
            let copyWorkers = buffering.copyWorkers(concurrencyPlan.copyWorkers)
            #endif
            #else
            let copyWorkers = concurrencyPlan.copyWorkers
            #endif
            // The record says what ran, not what was chosen: Quick verifies nothing,
            // so no verify worker; without pipelining each backup is verified in
            // one sequential pass, so one. Auto counts as limiting only a stage
            // whose Auto value was actually used.
            let autoDecidedAStage = concurrencyChoice.copyWorkers == nil || (shouldPipelineVerify && concurrencyChoice.verifyWorkers == nil)
            let recordedConcurrency = TransferConcurrencyPlan(
                copyWorkers: copyWorkers,
                verifyWorkers: shouldPipelineVerify ? concurrencyPlan.verifyWorkers : (operation.verificationMode == .quick ? 0 : 1),
                verifyLanes: verifyLanes,
                limitedForRotationalMedia: concurrencyPlan.limitedForRotationalMedia && autoDecidedAStage)
            SharedLogger.info(
                "Workers: copy \(recordedConcurrency.copyWorkers), verify \(recordedConcurrency.verifyWorkers) in \(recordedConcurrency.verifyLanes) lane(s)"
                    + (shouldPipelineVerify || operation.verificationMode == .quick ? "" : " (verify after copy, one pass)")
                    + (recordedConcurrency.limitedForRotationalMedia ? " (Auto, limited for a spinning drive)" : "")
                    + "; storage \(storageMedia.map(\.rawValue))",
                category: .transfer)

            for destination in fanOutDestinations {
                SharedLogger.info(
                    "➡️ Starting destination \(destination.index + 1)/\(destinationCount): \(destination.root.logicalRootURL.path)",
                    category: .transfer
                )
            }

            // A first clip may take hours. Enter the copy stage before its
            // first completed-file callback, without advancing any result or
            // percentage. Live destination I/O can then appear immediately.
            if !fanOutDestinations.isEmpty {
                emitProgress(.copying, nil, await ledger.snapshot(), Date(), nil)
            }

            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            var configured = fanOutHooks
            if buffering != .ordinary {
                if configured == nil { configured = DestinationWriter.FanOutHooks() }
                configured?.buffering = buffering
            }
            if buffering == .independent || buffering == .cascade {
                configured?.useIndependentWriters = true
                configured?.useVerifiedRelay = buffering == .cascade
            }
            if let save = operation.settings.savePrefix, operation.verificationMode == .standard,
               buffering == .ordinary, pinnedByIndex[0]?.supportsPrefixCapture == true {
                if configured == nil { configured = DestinationWriter.FanOutHooks() }
                // Only a hint for a later recovery, which checks it against
                // the card and the old backup before using a byte. Failing to
                // save or clear one says nothing about this copy.
                configured?.saveCheckpoint = { _, ticket in try? save(ticket.path, ticket, sourceFingerprint) }
                configured?.retireCheckpoint = { path in try? save(path, nil, sourceFingerprint) }
            }
            if let read = operation.settings.readPrefix {
                guard buffering == .ordinary, operation.verificationMode == .standard,
                      fanOutDestinations.count == destinationCount else {
                    throw FileOperationError.unsafeOperation("Reconnect every backup to recover in new folders.")
                }
                if configured == nil { configured = DestinationWriter.FanOutHooks() }
                configured?.readCheckpoint = read
            }
            let usesRelay = configured?.useVerifiedRelay == true
            if usesRelay {
                guard shouldPipelineVerify, operation.verificationMode == .standard, destinationCount >= 2 else {
                    throw FileOperationError.unsafeOperation("Cascading requires Standard verification and at least two backups.")
                }
                configured?.isEmptyFile = { manifestSizeByRelativePath[$0] == 0 }
            }
            // A backup that did not open has already failed on its own. Without
            // the first one the rest copy straight from the card.
            if usesRelay, let primary = pinnedByIndex[0] {
                configured?.primaryRejected = { path in
                    guard let verified = await ledger.result(relativePath: path, destination: 0),
                          verified.success else { return }
                    var failure = FileOperationResult(sourceURL: verified.sourceURL,
                        destinationURL: verified.destinationURL, success: false,
                        error: completionGateError(
                            "\(verified.destinationURL.lastPathComponent) passed its check, but the first backup could not give the same data back for the others. Keep the source media.",
                            reason: .destinationReadbackFailed),
                        fileSize: verified.fileSize, verificationResult: nil, processingTime: 0)
                    failure.recordedChecksumBeforeFailure = verified.verifiedChecksum
                    await ledger.record(failure, relativePath: path, destination: 0)
                    await onFileResult?(failure)
                }
                configured?.primaryReadback = { path in
                    try Task.checkCancellation()
                    // A copy failure already has a terminal result. A tentative
                    // copy without read evidence must never keep its success bit.
                    guard let copied = await ledger.result(relativePath: path, destination: 0),
                          copied.success else { return nil }
                    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
                    let missingProof = self.fanOutHooks?.omitRelayEvidence?(path) == true
                    #else
                    let missingProof = false
                    #endif
                    guard !copied.wasReused, !missingProof,
                          let original = await sourceReadEvidence.evidence(for: path),
                          let sha = original.digests.sha256?.lowercased(), sha.utf8.count == 64,
                          let source = manifestURLByRelativePath[path], let size = manifestSizeByRelativePath[path],
                          copied.fileSize == size, original.identity.size == size else {
                        let failure = FileOperationResult(sourceURL: copied.sourceURL,
                            destinationURL: copied.destinationURL, success: false,
                            error: FileOperationError.unsafeOperation("Missing relay evidence. Keep the original."),
                            fileSize: copied.fileSize, verificationResult: nil, processingTime: 0)
                        await ledger.recordVerifyFailure(failure, relativePath: path, destination: 0)
                        await onFileResult?(failure)
                        return nil
                    }
                    let job = VerifyJob(source: source, destination: copied.destinationURL, relativePath: path,
                        fileSize: size, destinationIndex: 0, pinnedRoot: primary,
                        sourceReadEvidence: original, ordinal: fileOrdinals[path] ?? 0)
                    try await verifyLimiter.withPermit { try await verify(job) }
                    guard let verified = await ledger.result(relativePath: path, destination: 0),
                          verified.success, verified.recopyOutcome == nil, verified.failedOutputMarking == nil,
                          let proof = verified.verificationResult, proof.isValid, proof.fileSize == size,
                          proof.sourceChecksum.lowercased() == sha, proof.destinationChecksum.lowercased() == sha,
                          let identity = proof.destinationReadIdentity, identity.size == size else { return nil }
                    return .init(path: path, identity: identity, sha: sha,
                                 cardModificationSeconds: Int(original.identity.modificationSeconds))
                }
            }
            #else
            let configured = fanOutHooks
            #endif
            try await DestinationWriter.copyAllSafelyFanOut(
                from: operation.sourceURL,
                toPinnedRoots: fanOutDestinations,
                verificationMode: operation.verificationMode,
                workers: copyWorkers,
                checksumService: self.checksumService,
                preEnumeratedFiles: sourceFileURLs,
                streams: streams,
                attemptID: operation.id,
                pauseCheck: { try await pauseGate.wait() },
                hooks: configured,
                onIOBytes: onIOBytes,
                onSourceReadEvidence: { relativePath, evidence in
                    await sourceReadEvidence.record(evidence, for: relativePath)
                },
                onPublished: { destIndex, relativePath, file in
                    await publishedFiles.record(file, destinationIndex: destIndex, relativePath: relativePath)
                },
                onEmptyFolderFailure: { destIndex, folder in
                    missingEmptyFolders.withLock { $0[destIndex] = folder }
                },
                onProgress: { destIndex, relativePath, fileSize, wasReused in
                    if wasReused { await reusedFileKeys.record(destinationIndex: destIndex, relativePath: relativePath) }
                    guard let pinnedDestination = pinnedByIndex[destIndex] else { return }
                    let srcURL = manifestURLByRelativePath[relativePath]
                        ?? operation.sourceURL.appendingPathComponent(relativePath)
                    let dstURL = pinnedDestination.logicalRootURL.appendingPathComponent(relativePath)
                    let copyResult = FileOperationResult(
                        sourceURL: srcURL,
                        destinationURL: dstURL,
                        success: true,
                        error: nil,
                        fileSize: max(0, fileSize),
                        verificationResult: nil,
                        processingTime: 0,
                        wasReused: wasReused
                    )
                    workMeter.copied(path: relativePath, destination: destIndex, wasReused: wasReused)
                    let copied = await ledger.recordCopy(
                        copyResult,
                        relativePath: relativePath,
                        destination: destIndex,
                        now: Date()
                    )
                    if copied.log {
                        let formatted = ByteCountFormatter.string(fromByteCount: copied.snapshot.bytesCopied, countStyle: .file)
                        SharedLogger.debug("Copy progress: files=\(copied.snapshot.filesCopied)/\(totalFiles) bytes=\(formatted)", category: .transfer)
                    }
                    await onFileResult?(copyResult)

                    var enqueue = shouldPipelineVerify
                    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                    if usesRelay, destIndex == 0,
                       !srcURL.lastPathComponent.hasPrefix("._"), !streams.contains(relativePath),
                       manifestSizeByRelativePath[relativePath] != 0 { enqueue = false }
                    #endif
                    if enqueue {
                        submitVerify(VerifyJob(
                            source: srcURL, destination: dstURL, relativePath: relativePath,
                            fileSize: max(0, fileSize), destinationIndex: destIndex,
                            pinnedRoot: pinnedDestination,
                            sourceReadEvidence: await sourceReadEvidence.evidence(for: relativePath),
                            ordinal: fileOrdinals[relativePath] ?? 0
                        ))
                    }

                    if copied.emit {
                        emitProgress(.copying, relativePath, copied.snapshot, Date(), nil)
                    }
                },
                onError: { destIndex, relativePath, error in
                    guard let pinnedDestination = pinnedByIndex[destIndex] else { return }
                    let failure = await sourcePresence.explaining(error)
                    let nsError = failure as NSError
                    SharedLogger.error("Copy error on dest #\(destIndex + 1): \(relativePath) – \(nsError.domain)(\(nsError.code)): \(nsError.localizedDescription)", category: .transfer)
                    let srcURL = manifestURLByRelativePath[relativePath]
                        ?? operation.sourceURL.appendingPathComponent(relativePath)
                    let dstURL = pinnedDestination.logicalRootURL.appendingPathComponent(relativePath)
                    let result = FileOperationResult(
                        sourceURL: srcURL,
                        destinationURL: dstURL,
                        success: false,
                        error: failure,
                        fileSize: manifestSizeByRelativePath[relativePath] ?? 0,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    await ledger.recordCopyFailure(
                        result,
                        relativePath: relativePath,
                        destination: destIndex
                    )
                    await onFileResult?(result)
                }
            )

            for destIndex in operation.destinationURLs.indices {
                guard let pinnedDestination = pinnedDestinations[destIndex] else { continue }
                let destFolder = pinnedDestination.logicalRootURL
                // Verification pass per file
                SharedLogger.info("🔎 Starting verify on destination \(destIndex + 1)/\(destinationCount): \(destFolder.lastPathComponent)", category: .transfer)
                // If pipelining is enabled, we skip the sequential verification pass for this destination
                if operation.verificationMode != .quick && shouldPipelineVerify == false {
                    // Perf 1: reuse the source manifest instead of re-enumerating filesystem
                    for entry in sourceManifest {
                            try Task.checkCancellation()
                            try await waitIfPaused()
                            let fileURL = entry.url
                            let relativePath = entry.relativePath
                            // A failed copy left nothing of ours to verify. What
                            // is at that name may be a file BitMatch refused to
                            // overwrite; checking it could mark and replace it.
                            if await ledger.alreadyFailed(relativePath: relativePath, destination: destIndex) {
                                let event = await ledger.beginSequentialVerify(now: Date())
                                if event.emit { emitProgress(.verifying, fileURL.lastPathComponent, event.snapshot, Date(), nil) }
                                continue
                            }
                            let destinationFileURL = destFolder.appendingPathComponent(relativePath)
                            let fileStartTime = Date()
                            let ordinal = fileOrdinals[relativePath] ?? 0
                            var diagnosticOutcome: SharedLogger.VerifyOutcome = .failed
                            SharedLogger.verifyEvent(.verifyStarted, run: diagnosticRun, ordinal: ordinal, destinationIndex: destIndex, bytes: 0, totalBytes: max(0, entry.size))
                            defer {
                                SharedLogger.verifyEvent(.verifyFinished, run: diagnosticRun, ordinal: ordinal, destinationIndex: destIndex, bytes: (diagnosticOutcome == .matched || diagnosticOutcome == .mismatched) ? max(0, entry.size) : nil, totalBytes: max(0, entry.size), outcome: diagnosticOutcome)
                            }

                            do {
                                let sizeForVerify = max(0, entry.size)
                                // Verification reads the destination through the pinned
                                // directory descriptor; this URL is report metadata only.
                                let event = await ledger.beginSequentialVerify(now: Date())
                                if event.emit {
                                    emitProgress(
                                        .verifying, fileURL.lastPathComponent, event.snapshot, Date(),
                                        Double(event.snapshot.filesVerified) / Double(max(1, totalFiles))
                                    )
                                }
                                let identityBeforeVerify = (try? pinnedDestination.currentRegularFileIdentity(at: relativePath)) ?? nil
                                let checked = try await TransferDiagnostics.$runID.withValue(diagnosticRun) {
                                    try await TransferDiagnostics.$verifyOrdinal.withValue(ordinal) {
                                        try await DestinationWriter.verifyPinnedDestinationFileAndInspectClip(
                                            source: fileURL,
                                            pinnedRoot: pinnedDestination,
                                            relativePath: relativePath,
                                            verificationMode: operation.verificationMode,
                                            checksumService: self.checksumService,
                                            clipURL: destinationFileURL,
                                            sourceReadEvidence: await sourceReadEvidence.evidence(for: relativePath),
                                            destinationIndex: destIndex,
                                            hooks: fanOutHooks,
                                            onIOBytes: onIOBytes
                                        )
                                    }
                                }
                                diagnosticOutcome = checked.verification.matches ? .matched : .mismatched
                                if checked.verification.matches { workMeter.verified(path: relativePath, destination: destIndex) }
                                let verificationResult = checked.verification
                                var effectiveDestination = destinationFileURL
                                var failedOutputMarking: String?
                                if !verificationResult.matches,
                                   await !reusedFileKeys.contains(destinationIndex: destIndex, relativePath: relativePath) {
                                    let marked = markedDestination(
                                        pinnedRoot: pinnedDestination, relativePath: relativePath,
                                        identityBeforeVerify: identityBeforeVerify,
                                        published: await publishedFiles.file(destinationIndex: destIndex, relativePath: relativePath),
                                        originalURL: destinationFileURL)
                                    effectiveDestination = marked.url
                                    failedOutputMarking = marked.marking
                                }

                                let fileSize = streams.contains(relativePath) ? verificationResult.fileSize : sizeForVerify
                                var result = FileOperationResult(
                                    sourceURL: fileURL,
                                    destinationURL: effectiveDestination,
                                    success: verificationResult.matches,
                                    error: nil,
                                    fileSize: fileSize,
                                    verificationResult: verificationResult,
                                    processingTime: Date().timeIntervalSince(fileStartTime),
                                    clipIntegrity: checked.clipIntegrity,
                                    failedOutputMarking: failedOutputMarking
                                )
                                if failedOutputMarking == "marked", !streams.contains(relativePath) {
                                    result = try await self.attemptRecopyAfterFailedReadback(
                                        source: fileURL, destination: destinationFileURL, relativePath: relativePath,
                                        fileSize: fileSize, destinationIndex: destIndex, pinnedRoot: pinnedDestination,
                                        verificationMode: operation.verificationMode, sourceRoot: operation.sourceURL,
                                        mismatch: result, onFileResult: onFileResult,
                                        sourceReadEvidence: await sourceReadEvidence.evidence(for: relativePath),
                                        hooks: fanOutHooks, onIOBytes: onIOBytes)
                                    if result.success { workMeter.verified(path: relativePath, destination: destIndex) }
                                }
                                await ledger.record(
                                    result,
                                    relativePath: relativePath,
                                    destination: destIndex
                                )
                                await onFileResult?(result)
                                emitProgress(.verifying, fileURL.lastPathComponent, await ledger.snapshot(), Date(), nil)

                            } catch is CancellationError {
                                diagnosticOutcome = .cancelled
                                throw CancellationError()
                            } catch {
                                let nsErr = error as NSError
                                SharedLogger.error("Verify error on dest #\(destIndex + 1): \(fileURL.lastPathComponent) – \(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription)", category: .transfer)
                                let result = FileOperationResult(
                                    sourceURL: fileURL,
                                    destinationURL: destinationFileURL,
                                    success: false,
                                    error: await sourcePresence.explaining(verifyReadbackError(error)),
                                    fileSize: entry.size,
                                    verificationResult: nil,
                                    processingTime: Date().timeIntervalSince(fileStartTime)
                                )
                                await ledger.record(
                                    result,
                                    relativePath: relativePath,
                                    destination: destIndex
                                )
                                await onFileResult?(result)
                            }
                            // Copies were counted in the copy callbacks.
                    } // end file iteration
                } // end non-pipelined verify

                SharedLogger.info("✅ Completed destination \(destIndex + 1)/\(destinationCount): \(destFolder.path)", category: .transfer)
            }

            SharedLogger.transferEvent(.copyDrained, run: TransferDiagnostics.runID ?? operation.id, taskCancelled: Task.isCancelled)
            for continuation in laneSubmitters.values { continuation.finish() }
            try await run.waitForAll()
            SharedLogger.transferEvent(.verificationDrained, run: TransferDiagnostics.runID ?? operation.id, taskCancelled: Task.isCancelled)
            return recordedConcurrency
        }
        try Task.checkCancellation()

        // Settle each fresh empty-file proof and its result callback before
        // the existing source/destination/root completion gates.
        // A number that changes after this read is accepted at final coverage.
        if operation.verificationMode != .quick {
            for (destIndex, _) in operation.destinationURLs.enumerated() {
                guard let pinned = pinnedDestinations[destIndex] else { continue }
                for entry in sourceManifest where entry.size == 0 && entry.plannedStreamSize == nil {
                    try Task.checkCancellation()
                    guard var row = await ledger.result(relativePath: entry.relativePath, destination: destIndex),
                          row.success, let previous = row.verificationResult,
                          previous.isValid, let readIdentity = previous.destinationReadIdentity else { continue }
                    if let transform = fanOutHooks?.recordedIdentityBeforeFinalCoverage {
                        let injectedIdentity = transform(destIndex, entry.relativePath, readIdentity)
                        let injected = VerificationResult(
                            sourceChecksum: previous.sourceChecksum, destinationChecksum: previous.destinationChecksum,
                            matches: previous.matches, checksumType: previous.checksumType,
                            processingTime: previous.processingTime, fileSize: previous.fileSize,
                            sourceDigests: previous.sourceDigests, destinationDigests: previous.destinationDigests,
                            destinationReadIdentity: injectedIdentity
                        )
                        var rewritten = FileOperationResult(
                            sourceURL: row.sourceURL, destinationURL: row.destinationURL, success: row.success,
                            error: row.error, fileSize: row.fileSize, verificationResult: injected,
                            processingTime: row.processingTime, clipIntegrity: row.clipIntegrity, wasReused: row.wasReused
                        )
                        rewritten.excludedAppleDouble = row.excludedAppleDouble
                        rewritten.skippedFinderMetadata = row.skippedFinderMetadata
                        row = rewritten
                        // Only test-supplied evidence is changed. The strict
                        // pass must see it even if this prototype is disabled.
                        await ledger.record(row, relativePath: entry.relativePath, destination: destIndex)
                    }
                    let current = try? pinned.currentRegularFileIdentity(at: entry.relativePath)
                    guard current != row.verificationResult?.destinationReadIdentity else { continue }
                    do {
                        _ = try await DestinationWriter.refreshEmptyFile(
                            row, currentIdentity: current, pinnedRoot: pinned,
                            relativePath: entry.relativePath, mode: operation.verificationMode,
                            destinationIndex: destIndex, hooks: fanOutHooks,
                            publish: { refreshed in
                                await ledger.record(refreshed, relativePath: entry.relativePath, destination: destIndex)
                                await onFileResult?(refreshed)
                            }
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        SharedLogger.transferError(error, run: TransferDiagnostics.runID ?? operation.id)
                        // A failed fresh proof is final, including failure after
                        // publication. Never leave its tentative success in the ledger.
                        let failure = FileOperationResult(
                            sourceURL: entry.url, destinationURL: row.destinationURL, success: false,
                            error: completionGateError("Destination changed or could not be checked during a fresh empty-file proof. Keep the source media.", reason: .destinationCheckFailed),
                            fileSize: entry.size, verificationResult: nil, processingTime: 0
                        )
                        await ledger.record(failure, relativePath: entry.relativePath, destination: destIndex)
                        await onFileResult?(failure)
                    }
                }
            }
        }
        try Task.checkCancellation()

        // Re-read only source metadata. Any path, size, or modification-time
        // change invalidates the whole run, including a file added after the
        // initial manifest was captured.
        let finalSourceEnumeration = try await taggingSourceReadFailure(sourcePresence) {
            try await BoundedBlockingExecutor.transfer.performCancellable { [fileSystem] check in
                let sourceURL = operation.sourceURL
                let scoped = fileSystem.startAccessing(url: sourceURL)
                defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                return try CardSource.enumerateSource(base: sourceURL, copiesHDE: operation.settings.copiesHDE, checkCancellation: check)
            }
        }
        // An entry BitMatch does not copy that appeared or vanished during the
        // run is a changed card too; the regular-file comparison cannot see it.
        let unsupportedChanged = Set(finalSourceEnumeration.unsupported) != Set(unsupportedEntries)
        // Skipped Finder view files are compared by what they are, not by
        // size or date: Finder may rewrite or delete one at any time. One
        // still present must still be a Finder view file.
        // A `.DS_Store` Finder created during the run, at a path the card
        // did not have at Start, is ignored the same way when it proves to
        // be a Finder view file: no row, not copied. Anything else new
        // still changes the card.
        var newFinderPaths: Set<String> = []
        if operation.settings.skipFinderViewFiles {
            let initialPaths = Set(completeSourceManifest.map(\.relativePath))
            let candidates = finalSourceEnumeration.files.filter {
                FinderMetadataSelection.isFinderName($0.url.lastPathComponent) && !initialPaths.contains($0.relativePath)
            }
            if !candidates.isEmpty {
                newFinderPaths = Set(try await taggingSourceReadFailure(sourcePresence) {
                    try await BoundedBlockingExecutor.transfer.performCancellable { [fileSystem] check in
                        let sourceURL = operation.sourceURL
                        let scoped = fileSystem.startAccessing(url: sourceURL)
                        defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                        let found = try candidates.filter { try Self.isStillFinderViewFile($0, checkCancellation: check) }
                            .map(\.relativePath)
                        // A new companion counts only beside a file that is skipped too.
                        let known = skippedPaths.union(found)
                        return found.filter { FinderMetadataSelection.path(besideCompanion: $0).map(known.contains) ?? true }
                    }
                })
            }
        }
        let comparedInitial = skipped.isEmpty ? completeSourceManifest
            : completeSourceManifest.filter { !skippedPaths.contains($0.relativePath) }
        let comparedCurrent = skipped.isEmpty && newFinderPaths.isEmpty ? finalSourceEnumeration.files
            : finalSourceEnumeration.files.filter {
                !skippedPaths.contains($0.relativePath) && !newFinderPaths.contains($0.relativePath)
            }
        if let reason = sourceChangeReason(initial: comparedInitial, current: comparedCurrent)
            ?? (unsupportedChanged ? "The source's links, pipes, devices or resource forks changed during the transfer" : nil) {
            let error = completionGateError(reason, reason: .sourceUnstable)
            var recoveryInfo = error.userInfo
            recoveryInfo["BitMatchFailureDetail"] = SourceFaultLineage.cardChangedInRecoveryDetail
            let recoveryError = NSError(domain: error.domain, code: error.code, userInfo: recoveryInfo)
            for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
                let root = pinnedDestinations[destIndex]?.logicalRootURL
                    ?? SafetyValidator.resolvedDestinationRoot(
                        source: operation.sourceURL,
                        destination: destinationURL,
                        settings: operation.settings
                    )
                for entry in sourceManifest {
                    // A file that failed for its own reason keeps it. It may
                    // say that the card could not be read.
                    let earlier = await ledger.result(relativePath: entry.relativePath, destination: destIndex)
                    // One that only blames an earlier copy knows nothing about
                    // the card, and must not hide that it changed.
                    let inRecovery = earlier?.success == false
                        && earlier?.failureReason == ResultFailureReason.earlierCopyUnusable.rawValue
                    if earlier?.success == false, !inRecovery { continue }
                    var failure = FileOperationResult(
                        sourceURL: entry.url,
                        destinationURL: root.appendingPathComponent(entry.relativePath),
                        success: false,
                        error: inRecovery ? recoveryError : error,
                        fileSize: entry.size,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    // Tells a card that changed afterwards from one that read badly.
                    failure.recordedChecksumBeforeFailure = earlier?.verifiedChecksum
                    await ledger.record(
                        failure,
                        relativePath: entry.relativePath,
                        destination: destIndex
                    )
                    await onFileResult?(failure)
                }
            }
        }
        // A skipped path that vanished, or that Finder rewrote as another
        // Bud1 file, is not a change. One that no longer passes the
        // classifier is ordinary data this run never copied.
        var skippedNoLongerFinderFiles: [String] = []
        if !skipped.isEmpty {
            let noLongerFinderFiles = try await taggingSourceReadFailure(sourcePresence) {
                try await BoundedBlockingExecutor.transfer.performCancellable { [fileSystem] check in
                    let sourceURL = operation.sourceURL
                    let scoped = fileSystem.startAccessing(url: sourceURL)
                    defer { if scoped { fileSystem.stopAccessing(url: sourceURL) } }
                    return try Self.changedSkippedFinderPaths(skipped, checkCancellation: check)
                }
            }
            skippedNoLongerFinderFiles = noLongerFinderFiles
            if !noLongerFinderFiles.isEmpty {
                let error = completionGateError(
                    "The card changed during the copy: \(noLongerFinderFiles.count) skipped Finder view \(noLongerFinderFiles.count == 1 ? "file is" : "files are") no longer a Finder view file (\(noLongerFinderFiles.joined(separator: ", "))). Run it again.",
                    reason: .sourceUnstable
                )
                let changed = Set(noLongerFinderFiles)
                for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
                    let root = pinnedDestinations[destIndex]?.logicalRootURL
                        ?? SafetyValidator.resolvedDestinationRoot(
                            source: operation.sourceURL,
                            destination: destinationURL,
                            settings: operation.settings
                        )
                    for entry in skipped where changed.contains(entry.relativePath) {
                        // Not a skip any more: the row counts as a failure.
                        let failure = FileOperationResult(
                            sourceURL: entry.url,
                            destinationURL: root.appendingPathComponent(entry.relativePath),
                            success: false,
                            error: error,
                            fileSize: entry.size,
                            verificationResult: nil,
                            processingTime: 0
                        )
                        await ledger.record(failure, relativePath: entry.relativePath, destination: destIndex)
                        await onFileResult?(failure)
                    }
                }
            }
        }

        var readback = Array(repeating: [VerifiedFileIdentity](), count: operation.destinationURLs.count)
        for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
            guard let pinned = pinnedDestinations[destIndex] else { continue }
            let actual: [String: FileEntry]
            do {
                actual = try uniqueDestinationMetadata(pinned.regularFileMetadata())
            } catch {
                let reason = "\(destinationURL.lastPathComponent)'s files could not be checked at the end of the run: \(error.localizedDescription)"
                let failure = completionGateError(reason, reason: .destinationCheckFailed)
                for entry in sourceManifest {
                    if await ledger.alreadyFailed(
                        relativePath: entry.relativePath,
                        destination: destIndex
                    ) { continue }
                    var row = FileOperationResult(
                        sourceURL: entry.url,
                        destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                        success: false,
                        error: failure,
                        fileSize: entry.size,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    row.recordedChecksumBeforeFailure = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?.verifiedChecksum
                    await ledger.record(row, relativePath: entry.relativePath, destination: destIndex)
                    await onFileResult?(row)
                }
                continue
            }
            for (entryIndex, entry) in sourceManifest.enumerated() {
                if await ledger.alreadyFailed(
                    relativePath: entry.relativePath,
                    destination: destIndex
                ) { continue }
                // An ASC MHL chain an earlier run added to is longer than the
                // card's, and a stream announced no size at all. The identity
                // check below still has to match.
                var extendedSize: Int64?
                if ASCMHLExtension.isChain(entry.relativePath) || entry.plannedStreamSize != nil {
                    extendedSize = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?
                        .verificationResult?.destinationReadIdentity?.size
                }
                guard let destinationEntry = actual[entry.relativePath],
                      destinationEntry.size == entry.size || destinationEntry.size == extendedSize else {
                    let present = actual[entry.relativePath] != nil
                    let reason = present
                        ? "\(destinationURL.lastPathComponent)'s \(entry.relativePath) changed size after BitMatch checked it. Keep the source media."
                        : "\(destinationURL.lastPathComponent) is missing \(entry.relativePath) at the end of the run."
                    var failure = FileOperationResult(
                        sourceURL: entry.url,
                        destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                        success: false,
                        error: completionGateError(reason, reason: present
                            ? .destinationSizeChangedAfterCheck : .destinationMissingAfterCheck),
                        fileSize: entry.size,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    failure.recordedChecksumBeforeFailure = await ledger.result(
                        relativePath: entry.relativePath, destination: destIndex
                    )?.verifiedChecksum
                    await ledger.record(
                        failure,
                        relativePath: entry.relativePath,
                        destination: destIndex
                    )
                    await onFileResult?(failure)
                    continue
                }
                if operation.verificationMode != .quick {
                    let verifiedRow = await ledger.result(
                        relativePath: entry.relativePath,
                        destination: destIndex
                    )
                    let verifiedIdentity = verifiedRow?.verificationResult?.destinationReadIdentity
                    var lookupError: Error?
                    let currentIdentity: VerifiedFileIdentity?
                    do { currentIdentity = try pinned.currentRegularFileIdentity(at: entry.relativePath) }
                    catch { currentIdentity = nil; lookupError = error }
                    // An empty file may get another number on exFAT, also since
                    // the fresh read above. It has no contents that could differ.
                    let isEmpty = entry.size == 0 && entry.plannedStreamSize == nil
                    if let verifiedIdentity, let currentIdentity, currentIdentity == verifiedIdentity
                        || (isEmpty && verifiedIdentity.isSameEmptyFile(as: currentIdentity)) {
                        readback[destIndex].append(currentIdentity)
                    } else {
                        SharedLogger.destinationIdentityRejected(
                            run: TransferDiagnostics.runID ?? operation.id, destinationIndex: destIndex,
                            sourceOrdinal: entryIndex + 1, bytes: entry.size, wasReused: verifiedRow?.wasReused ?? false,
                            recorded: verifiedIdentity, current: currentIdentity, lookupError: lookupError
                        )
                        let reason = "\(destinationURL.lastPathComponent)'s \(entry.relativePath) changed or could not be rechecked after verification. Keep the source media."
                        // A changed identity means something else wrote the
                        // file; no recorded identity or a failed lookup means
                        // the check itself could not be made.
                        let changed = verifiedIdentity != nil && currentIdentity != nil
                        var failure = FileOperationResult(
                            sourceURL: entry.url,
                            destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                            success: false,
                            error: completionGateError(reason, reason: changed
                                ? .destinationChangedAfterCheck : .destinationCheckFailed),
                            fileSize: entry.size,
                            verificationResult: nil,
                            processingTime: 0
                        )
                        failure.recordedChecksumBeforeFailure = verifiedRow?.verifiedChecksum
                        await ledger.record(
                            failure,
                            relativePath: entry.relativePath,
                            destination: destIndex
                        )
                        await onFileResult?(failure)
                    }
                }
            }
        }

        // A pinned descriptor can keep reading a directory after the selected
        // path is renamed. Safe completion also requires that path to retain
        // the same device and inode.
        for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
            guard let pinned = pinnedDestinations[destIndex],
                  !pinned.logicalRootStillMatchesPinnedDirectory() else { continue }
            let reason = "\(destinationURL.lastPathComponent)'s folder was moved or renamed during the copy."
            let error = completionGateError(reason, reason: .destinationCheckFailed)
            for entry in sourceManifest {
                if await ledger.alreadyFailed(
                    relativePath: entry.relativePath,
                    destination: destIndex
                ) { continue }
                var failure = FileOperationResult(
                    sourceURL: entry.url,
                    destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                    success: false,
                    error: error,
                    fileSize: entry.size,
                    verificationResult: nil,
                    processingTime: 0
                )
                failure.recordedChecksumBeforeFailure = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?.verifiedChecksum
                await ledger.record(
                    failure,
                    relativePath: entry.relativePath,
                    destination: destIndex
                )
                await onFileResult?(failure)
            }
        }

        // An empty folder has no file row to fail, but the backup is not the
        // whole card without it.
        for (destIndex, folder) in missingEmptyFolders.withLock({ $0 }) {
            guard let pinned = pinnedDestinations[destIndex] else { continue }
            let error = completionGateError(
                "The empty folder \(folder) could not be made on \(operation.destinationURLs[destIndex].lastPathComponent). Keep the source.",
                reason: .destinationCheckFailed
            )
            for entry in sourceManifest {
                if await ledger.alreadyFailed(relativePath: entry.relativePath, destination: destIndex) { continue }
                var row = FileOperationResult(
                    sourceURL: entry.url,
                    destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                    success: false,
                    error: error,
                    fileSize: entry.size,
                    verificationResult: nil,
                    processingTime: 0
                )
                row.recordedChecksumBeforeFailure = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?.verifiedChecksum
                await ledger.record(row, relativePath: entry.relativePath, destination: destIndex)
                await onFileResult?(row)
            }
        }

        // Unplugging right after "Safe to erase" must not lose the last name.
        for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
            guard let pinned = pinnedDestinations[destIndex], !pinned.usesDirectFinalPublication else { continue }
            do {
                try fanOutHooks?.beforeFinalNameFlush?(destIndex)
                try pinned.flushPublishedNames()
            } catch {
                let failure = completionGateError(
                    "\(destinationURL.lastPathComponent)'s last files could not be saved on the drive: \(error.localizedDescription). Keep the source.",
                    reason: .destinationCheckFailed
                )
                for entry in sourceManifest {
                    if await ledger.alreadyFailed(relativePath: entry.relativePath, destination: destIndex) { continue }
                    var row = FileOperationResult(
                        sourceURL: entry.url,
                        destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                        success: false,
                        error: failure,
                        fileSize: entry.size,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    row.recordedChecksumBeforeFailure = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?.verifiedChecksum
                    await ledger.record(row, relativePath: entry.relativePath, destination: destIndex)
                    await onFileResult?(row)
                }
            }
        }

        // A directly publishing destination (FAT, SMB) may expose a partial final-name file while
        // it is being written. Only the current attempt's validated marker may
        // advance from incomplete, and only after the ordinary independent
        // readback and exact selected-file coverage have passed. A card that
        // held entries BitMatch does not copy keeps the incomplete marker: the
        // regular files may all be verified, but the card is not all there.
        // So does a skipped Finder view file that turned into ordinary data
        // during the run: it was never copied.
        for (destIndex, destinationURL) in operation.destinationURLs.enumerated() {
            guard unsupportedEntries.isEmpty, skippedNoLongerFinderFiles.isEmpty,
                  let pinned = pinnedDestinations[destIndex],
                  pinned.usesDirectFinalPublication,
                  await ledger.hasSuccessfulCoverage(
                    destination: destIndex,
                    sourcePaths: sourceManifest.map(\.relativePath),
                    verificationMode: operation.verificationMode
                  ) else { continue }
            let status: TransferStatusMarker.Status = operation.verificationMode == .quick
                ? .copyCompleteUnverified : .filesVerified
            do {
                try pinned.finishPublicationStatus(status)
                try pinned.checkPublicationStatus(status)
            } catch {
                let failure = completionGateError(
                    "\(destinationURL.lastPathComponent)'s transfer status could not be saved or confirmed: \(error.localizedDescription). Keep the source.",
                    reason: .destinationCheckFailed
                )
                for entry in sourceManifest {
                    var row = FileOperationResult(
                        sourceURL: entry.url,
                        destinationURL: pinned.logicalRootURL.appendingPathComponent(entry.relativePath),
                        success: false,
                        error: failure,
                        fileSize: entry.size,
                        verificationResult: nil,
                        processingTime: 0
                    )
                    row.recordedChecksumBeforeFailure = await ledger.result(relativePath: entry.relativePath, destination: destIndex)?.verifiedChecksum
                    await ledger.record(row, relativePath: entry.relativePath, destination: destIndex)
                    await onFileResult?(row)
                }
            }
        }

        // The executor writes optional ASC MHL handoff records after authoritative verification.

        let finalResults = await ledger.results()
        // Excluded and skipped rows are outside the selected plan. A skipped
        // row the final gate failed is no longer flagged, so it counts here.
        let selectedResults = finalResults.filter { !$0.excludedAppleDouble && !$0.skippedFinderMetadata }
        let selectedFilesSucceeded = selectedResults.count == totalFiles
            && selectedResults.allSatisfy {
                $0.success && (operation.verificationMode == .quick || $0.verificationResult?.isValid == true)
            }
        // The executor owns the final verdict, including reports and ASC MHL.
        // Do not tell progress consumers that this pipeline completed if even
        // one selected copy or verification row failed or is missing.
        if selectedFilesSucceeded {
            let final = await ledger.snapshot()
            let finalWork = workMeter.snapshot()
            progressCallback(OperationProgress(
                overallProgress: 1.0,
                currentFile: nil,
                filesProcessed: final.filesCopied,
                totalFiles: totalFiles,
                currentStage: .completed,
                speed: nil,
                elapsedTime: Date().timeIntervalSince(startTime),
                averageSpeed: nil,
                peakSpeed: nil,
                bytesProcessed: final.bytesCopied,
                totalBytes: manifestBytes,
                stageProgress: nil,
                perDestinationTotals: final.perDestinationTotals,
                perDestinationCompleted: final.perDestinationCompleted,
                workBytesProcessed: finalWork.completed, totalWorkBytes: finalWork.total,
                perDestinationProgress: finalWork.perDestination
            ))
        }

        var completed = FileOperation(
            sourceURL: operation.sourceURL,
            destinationURLs: operation.destinationURLs,
            startTime: operation.startTime,
            endTime: Date(),
            results: finalResults,
            sourceManifest: completeSourceManifest.map(\.url),
            sourceFingerprint: sourceFingerprint,
            verificationMode: operation.verificationMode,
            settings: operation.settings,
            estimatedTotalBytes: operation.estimatedTotalBytes
        )
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        completed.sourceMediaConcern = sourceConcern
        if !streams.isEmpty { completed.noteCardConcern(HDEVolume.concern) }
        let permitsLiveEvidence = completed.sourceMediaConcern == nil
        #else
        let permitsLiveEvidence = true
        #endif
        if permitsLiveEvidence, selectedFilesSucceeded, operation.verificationMode != .quick,
           unsupportedEntries.isEmpty {
            completed.liveEvidence = LiveTransferEvidence(
                files: sourceManifest, readback: readback, destinations: operation.destinationURLs,
                roots: pinnedDestinations.compactMap { $0?.logicalRootURL },
                skipFinderFiles: operation.settings.skipFinderViewFiles, excluded: excluded, skipped: skipped)
        }
        completed.reviewedAppleDoubleExclusionPaths = excluded.map(\.relativePath)
        completed.skippedFinderMetadataPaths = operation.settings.skipFinderViewFiles ? skipped.map(\.relativePath) : nil
        completed.concurrency = recordedConcurrency
        if selectedFilesSucceeded, !writeClocks.isEmpty,
           !selectedResults.contains(where: { $0.wasReused || $0.recopyOutcome != nil }) {
            let writes = writeClocks.compactMap(\.measurement)
            if writes.count == destinationCount { completed.backupWrites = writes }
        }
        return completed
    }
}
