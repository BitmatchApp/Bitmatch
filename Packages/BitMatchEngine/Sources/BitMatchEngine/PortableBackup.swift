import Foundation
import CryptoKit
import Darwin

/// A portable inventory of one destination's recorded files. It has no
/// bookmarks, absolute paths, retry commands or card-clearance verdict.
public struct PortableBackup: Codable, Sendable {
    let version: Int
    public let transferID: UUID
    public let index: Int
    let originalVolume: UUID?
    public var canIdentifySourceVolume: Bool { originalVolume != nil }
    public let finished: Date
    public let hadIssues: Bool
    public let omittedPaths: [String]
    let plannedCount: Int
    public let files: [RecordedBackupFile]

    static let prefix = "BitMatch_Backup_"
    static let maximumBytes = 32 * 1024 * 1024
    public static let maximumFiles = 100_000

    /// Check before constructing another copy of a large in-memory inventory.
    public static func exceedsFileLimit(record: LocalTransferRecord, index: Int) -> Bool {
        guard let counts = record.plannedFileCounts, counts.indices.contains(index) else { return false }
        return counts[index] > maximumFiles
    }
    var fileName: String { "\(Self.prefix)\(transferID.uuidString)_\(index + 1).bitmatch" }

    init(record: LocalTransferRecord, index: Int) throws {
        guard !Self.exceedsFileLimit(record: record, index: index),
              record.resultDestinationURLs.count == record.destinations.count,
              let end = record.endedAt, let counts = record.plannedFileCounts, counts.indices.contains(index)
        else { throw BackupRecoveryError.evidence }
        let plan = try BackupRecoveryPlan(record: record, index: index)
        version = 1
        transferID = plan.transferID
        self.index = index
        originalVolume = plan.originalVolumeID.flatMap(UUID.init(uuidString:))
        finished = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970))
        hadIssues = record.state != .completed || record.retryOf != nil
        plannedCount = counts[index]
        files = plan.files
        let source = record.resolvedManifestRoot ?? record.runSourceURL ?? record.source.url
        let omitted = try record.results.filter { !$0.isInSelectedPlan }.map { row in
            guard let path = RecordedBackupFile.relative(row.path, under: source) else {
                throw BackupRecoveryError.evidence
            }
            return path
        }
        omittedPaths = Set(omitted).union(record.skippedFinderMetadataPaths ?? []).sorted()
        _ = try validate()
    }

    func validate() throws -> Int64 {
        guard version == 1, (0..<1024).contains(index), (1...Self.maximumFiles).contains(plannedCount),
              files.count == plannedCount, omittedPaths.count <= Self.maximumFiles,
              (0...32_503_680_000).contains(finished.timeIntervalSince1970)
        else { throw BackupRecoveryError.evidence }
        let sourcePaths = files.map(\.path) + omittedPaths
        let outputs = files.map(\.backupPath)
        for path in sourcePaths + outputs {
            // Count filesystem separators, including those adjacent to combining marks.
            guard path.utf8.count <= 4096, !path.utf8.contains(0), path.utf8.first != 0x2F,
                  path.utf8.count(where: { $0 == 0x2F }) < 255
            else { throw BackupRecoveryError.evidence }
        }
        try SafetyValidator.validatePortableRelativePaths(sourcePaths)
        try SafetyValidator.validatePortableRelativePaths(outputs)
        var total: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let (sum, overflow) = total.addingReportingOverflow(file.size)
            guard !overflow, file.size >= 0, file.sha256.utf8.count == 64,
                  file.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  RecordedBackupFile.matchesLayout(file.backupPath, original: file.path)
            else { throw BackupRecoveryError.evidence }
            total = sum
        }
        return total
    }

    // Detect torn writes and accidental edits. A matching digest does not
    // authenticate a receipt carried alongside the files it describes.
    func digest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }

    struct Envelope: Codable, Sendable {
        let receipt: PortableBackup
        let sha256: String

        func validate() throws {
            _ = try receipt.validate()
            guard try receipt.digest() == sha256 else { throw BackupRecoveryError.evidence }
        }
    }

    /// After journal settlement only. Create exclusively under the selected
    /// backup, even on filesystems that do not have hard links.
    public static func publish(record: LocalTransferRecord, index: Int) throws {
        guard record.reportSettings.makeReport else { throw BackupRecoveryError.evidence }
        let receipt = try Self(record: record, index: index)
        let data = try JSONEncoder().encode(Envelope(receipt: receipt, sha256: receipt.digest()))
        guard data.count <= maximumBytes else { throw BackupRecoveryError.evidence }
        let resource = record.destinations[index]
        let access = try resource.beginReadAccess()
        defer { access.release() }
        if let issue = BackupTargetPolicy.refusal(for: access.url, origin: .userChoice, source: record.runSourceURL ?? record.source.url) {
            throw FileOperationError.unsafeOperation(issue)
        }
        let root = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
        try resource.validateIdentity(at: access.url)
        try Task.checkCancellation()
        let fd = try root.openOrCreateDirectory(at: ["Reports"])
        defer { _ = Darwin.close(fd) }
        guard root.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
        let file = try PinnedDestinationDirectory.createDirectFinalFile(named: receipt.fileName, relativeTo: fd)
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try PinnedDestinationDirectory.flushToMedium(file)
        try PinnedDestinationDirectory.namedFileMatchesOpenFile(file, named: receipt.fileName, relativeTo: fd)
        try handle.close()
        try PinnedDestinationDirectory.synchronizeDirectory(fd)
        try resource.validateIdentity(at: access.url)
        guard try read(receipt.fileName, from: root).sha256 == receipt.digest() else { throw BackupRecoveryError.conflict }
    }

    static func read(_ name: String, from root: PinnedDestinationDirectory) throws -> Envelope {
        let path = "Reports/" + name
        let file = try root.openExistingRegularFile(at: path)
        let stamp = VerifiedFileIdentity(try file.snapshot())
        let handle = try file.readingHandle()
        defer { try? handle.close() }
        let size = try file.snapshot().st_size
        guard (1...Int64(maximumBytes)).contains(size) else { throw BackupRecoveryError.evidence }
        var data = Data()
        while data.count < size {
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: min(Int(size) - data.count, 1_048_576)),
                  !bytes.isEmpty else { throw BackupRecoveryError.conflict }
            data.append(bytes)
        }
        guard try root.currentRegularFileIdentity(at: path) == stamp,
              root.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        try envelope.validate()
        guard name == envelope.receipt.fileName else { throw BackupRecoveryError.evidence }
        return envelope
    }
}

/// This index is local and deliberately separate from the transfer journal.
/// The only trusted access token is created from the user's folder selection.
public struct ImportedBackup: Sendable, Identifiable {
    // Keep only summaries on screen. A day of receipts may contain hundreds
    // of thousands of rows. Load one inventory at a time and revalidate the
    // chosen one again when the user starts a check.
    public let id: String
    public let folder: String
    public let transferID: UUID
    public let finished: Date
    public let index: Int
    public let hadIssues: Bool
    public let omittedCount: Int
    public let fileCount: Int
    public let firstFile: String
    public let canIdentifySourceVolume: Bool
    private let cacheFile: URL
    // The content digest identifies the receipt, not the drive that was
    // selected. Reimporting the same receipt from another drive may replace
    // its cached resource while a check or recovery dialog is open.
    private struct Location: Sendable, Equatable {
        let path: Data
        let volume: String?
        let resource: String?
        let created: Date?
        let fileID: UInt64?

        init(_ folder: LocalTransferResource) {
            path = Data(folder.url.path.utf8)
            volume = folder.volumeID
            resource = folder.resourceID
            created = folder.creationDate
            fileID = folder.fileID
        }
    }
    private let reviewedLocation: Location
    // Each validated name is the digest of the entire receipt. Share the
    // reviewed set (copy-on-write) so rechecking one drive doesn't decode
    // every clip from every unrelated drive at each publication boundary.
    private var reviewedNames = Set<String>()

    private struct Cached: Codable {
        let envelope: PortableBackup.Envelope
        let resource: LocalTransferResource

        static func read(_ url: URL) throws -> Self {
            let data = try ClassicMHLFile(url: url).boundedData(maxBytes: PortableBackup.maximumBytes + 1_048_576)
            let item = try JSONDecoder().decode(Self.self, from: data)
            try item.envelope.validate()
            guard item.envelope.sha256 + ".json" == url.lastPathComponent else { throw BackupRecoveryError.evidence }
            return item
        }
    }

    public func plan() throws -> BackupRecoveryPlan {
        let item = try currentReceipt()
        return try BackupRecoveryPlan(imported: item.envelope.receipt, resource: item.resource, reviewedImport: self)
    }

    func requireCurrent() throws { _ = try currentReceipt() }

    private func currentReceipt() throws -> Cached {
        try Task.checkCancellation()
        let folder = cacheFile.deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let changed = FileOperationError.unsafeOperation(
            "The imported receipt changed, is missing or conflicts with another receipt. Keep all copies and review the backup records."
        )
        guard names.contains(cacheFile.lastPathComponent) else { throw changed }
        // New or previously unreadable entries could disagree with this
        // transfer. Rebuild the comparison in that case. A previously valid
        // receipt cannot change under the same name and still validate.
        if names.contains(where: { $0.hasSuffix(".json") && !reviewedNames.contains($0) }) {
            let latest = try Self.load(from: folder)
            guard !latest.conflicts.contains(transferID), latest.items.contains(where: { $0.id == id }) else {
                throw changed
            }
        }
        // Locations live outside the digest. Always validate the selected
        // receipt and the exact drive/folder reviewed, even for a known name.
        let item = try Cached.read(cacheFile)
        guard item.envelope.sha256 == id, Location(item.resource) == reviewedLocation else {
            throw BackupRecoveryError.conflict
        }
        try Task.checkCancellation()
        return item
    }

    public static func directory(journal: URL) -> URL {
        journal.deletingLastPathComponent().appendingPathComponent("ImportedBackups", isDirectory: true)
    }

    public struct Index: Sendable {
        public let items: [ImportedBackup]
        public let rejected: Int
        public let conflicts: Set<UUID>
    }

    /// Compare the source-side plan independently of the backup's folder
    /// layout or ordinal. Never resolve disagreement by timestamp.
    private static func comparisonKey(_ receipt: PortableBackup) throws -> SHA256.Digest {
        var hasher = SHA256()
        let encoder = JSONEncoder()
        hasher.update(data: try encoder.encode(receipt.originalVolume))
        hasher.update(data: try encoder.encode(receipt.finished))
        hasher.update(data: try encoder.encode(receipt.hadIssues))
        hasher.update(data: try encoder.encode(receipt.omittedPaths))
        for file in receipt.files {
            try Task.checkCancellation()
            hasher.update(data: try encoder.encode([file.path, String(file.size), file.sha256]))
        }
        return hasher.finalize()
    }

    public static func load(journal: URL) throws -> Index {
        try load(from: directory(journal: journal))
    }

    private static func load(from folder: URL) throws -> Index {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { names = [] }
        var records: [Self] = []
        var rejected = 0
        var conflicts = Set<UUID>()
        var known: [UUID: SHA256.Digest] = [:]
        var seen = Set<String>()
        for name in names where name.hasSuffix(".json") {
            try Task.checkCancellation()
            do {
                let file = folder.appendingPathComponent(name)
                let item = try Cached.read(file)
                let receipt = item.envelope.receipt
                let id = receipt.transferID
                if !seen.insert(receipt.fileName).inserted { conflicts.insert(id) }
                let key = try comparisonKey(receipt)
                if let prior = known[id], prior != key { conflicts.insert(id) }
                known[id] = key
                records.append(Self(id: item.envelope.sha256, folder: item.resource.url.lastPathComponent,
                                    transferID: id, finished: receipt.finished, index: receipt.index,
                                    hadIssues: receipt.hadIssues, omittedCount: receipt.omittedPaths.count,
                                    fileCount: receipt.files.count, firstFile: receipt.files[0].backupPath,
                                    canIdentifySourceVolume: receipt.canIdentifySourceVolume, cacheFile: file,
                                    reviewedLocation: Location(item.resource)))
            } catch is CancellationError { throw CancellationError() }
            catch { rejected += 1 }
        }
        let validNames = Set(records.map { $0.cacheFile.lastPathComponent })
        for index in records.indices where !conflicts.contains(records[index].transferID) {
            records[index].reviewedNames = validNames
        }
        return Index(items: records.sorted { $0.finished > $1.finished }, rejected: rejected, conflicts: conflicts)
    }

    /// Import only the selected backup's own Reports directory. Do not
    /// follow nested source folders or search other volumes.
    public static func scan(_ selection: URL, journal: URL) throws -> (added: Int, rejected: Int) {
        let resource = try LocalTransferResource(url: selection)
        let access = try resource.beginReadAccess()
        defer { access.release() }
        let root = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
        let reports: PinnedDestinationDirectory
        do {
            reports = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: ["Reports"], createMissing: false)
        } catch is CancellationError { throw CancellationError() }
        catch {
            throw FileOperationError.unsafeOperation("Couldn’t open Reports here. Choose the backup folder that contains Reports.")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: access.url.appendingPathComponent("Reports").path)
        let cache = directory(journal: journal)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        var added = 0, rejected = 0
        for name in names where name.hasPrefix(PortableBackup.prefix) && name.hasSuffix(".bitmatch") {
            try Task.checkCancellation()
            let envelope: PortableBackup.Envelope
            do { envelope = try PortableBackup.read(name, from: root) }
            catch is CancellationError { throw CancellationError() }
            catch { rejected += 1; continue }
            try resource.validateIdentity(at: access.url)
            guard reports.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
            let item = Cached(envelope: envelope, resource: resource)
            try DurableJSONFile.write(JSONEncoder().encode(item), to: cache.appendingPathComponent(envelope.sha256 + ".json"),
                                      what: "imported receipt", folder: "backup history")
            added += 1
        }
        return (added, rejected)
    }
}
