import Foundation
import CryptoKit
import Darwin

/// A file recorded by a settled transfer. No absolute media path or bookmark
/// leaves the journal. Each path is resolved relative to a pinned backup.
public struct RecordedBackupFile: Codable, Sendable, Equatable {
    public let path: String
    public let backupPath: String
    public let size: Int64
    public let sha256: String

    static func relative(_ path: String, under root: URL) -> String? {
        // Validate the original spelling before comparableComponents folds dot segments.
        guard path.utf8.first == 0x2F,
              PathContainment.validatedRelativeComponents(String(decoding: path.utf8.dropFirst(), as: UTF8.self)) != nil
        else { return nil }
        let parts = PathContainment.comparableComponents(path)
        let prefix = PathContainment.comparableComponents(root.path)
        guard parts.count > prefix.count, parts.starts(with: prefix) else { return nil }
        return parts.dropFirst(prefix.count).joined(separator: "/")
    }

    static func matchesLayout(_ output: String, original: String) -> Bool {
        output.utf8.elementsEqual(original.utf8) || PathContainment.hasRelativeSuffix(output, relative: original)
    }

    init?(row: ResultRow, source: URL, root: URL) {
        guard row.hasVerifiedCopyEvidence, row.isInSelectedPlan,
              let digest = row.checksum, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let original = Self.relative(row.path, under: source),
              let output = row.destinationPath.flatMap({ Self.relative($0, under: root) }),
              Self.matchesLayout(output, original: original) else { return nil }
        path = original
        backupPath = output
        size = row.size
        sha256 = digest.lowercased()
    }

    /// Read an open file exactly once, optionally delivering its bytes to a
    /// new output. A removed/replaced path cannot be validated via a stale fd.
    func read(from root: PinnedDestinationDirectory, at relative: String,
              expected: VerifiedFileIdentity? = nil,
              inspect: (FileHandle) throws -> Void = { _ in },
              consume: (Data) throws -> Void = { _ in }) throws -> VerifiedFileIdentity {
        try Task.checkCancellation()
        let file = try root.openExistingRegularFile(at: relative)
        let info = try file.snapshot()
        let identity = VerifiedFileIdentity(info)
        let mayBeExtended = ASCMHLExtension.isChain(path) && info.st_size > size
        guard info.st_size == size || mayBeExtended, expected == nil || identity == expected else {
            throw BackupRecoveryError.changed(path)
        }
        let handle = try file.readingHandle()
        defer { try? handle.close() }
        if mayBeExtended {
            // Give back the card's own record, without BitMatch's later entry.
            guard let bytes = try ASCMHLExtension.bytes(handle, size: Int64(info.st_size)),
                  let original = ASCMHLExtension.original(in: bytes, size: size, sha256: sha256) else {
                throw BackupRecoveryError.changed(path)
            }
            try consume(original)
            try inspect(handle)
            try confirmUntouched(file, info, in: root, at: relative)
            return identity
        }
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let data = try handle.read(upToCount: Int(min(1_048_576, remaining))),
                      !data.isEmpty else { throw BackupRecoveryError.changed(path) }
                remaining -= Int64(data.count)
                hash.update(data: data)
                try consume(data)
            }
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == sha256.lowercased() else { throw BackupRecoveryError.changed(path) }
        try Task.checkCancellation()
        try inspect(handle)
        try confirmUntouched(file, info, in: root, at: relative)
        return identity
    }

    private func confirmUntouched(_ file: PinnedDestinationFile, _ info: stat, in root: PinnedDestinationDirectory,
                                  at relative: String) throws {
        try confirmSame(try root.currentRegularFileIdentity(at: relative), as: VerifiedFileIdentity(info))
        guard file.nameStillMatchesPinnedFile(info), root.logicalRootStillMatchesPinnedDirectory() else {
            throw BackupRecoveryError.touched(path)
        }
    }

    /// The bytes matched a moment ago. The same size and modification date
    /// mean that something only touched the file, for example Finder.
    func confirmSame(_ current: VerifiedFileIdentity?, as checked: VerifiedFileIdentity) throws {
        guard let current, current.size == checked.size,
              current.modificationSeconds == checked.modificationSeconds,
              current.modificationNanoseconds == checked.modificationNanoseconds else {
            throw BackupRecoveryError.changed(path)
        }
        guard current == checked || current.isSameEmptyFile(as: checked) else { throw BackupRecoveryError.touched(path) }
    }
}

public enum BackupRecoveryError: LocalizedError {
    case evidence, storage, conflict, changed(String)
    /// The bytes matched, but something used the file during the check.
    case touched(String)
    public var errorDescription: String? {
        switch self {
        case .evidence: "This backup lacks a complete, consistent list of verified files and SHA-256 checksums."
        case .storage: "Choose a folder on a separate local drive. BitMatch must confirm both drives and exclude the original card."
        case .conflict: "The recovery folder changed or its name is already in use. Keep all copies and inspect the drive."
        case .changed(let path): "The file no longer matches the saved transfer. Check \(path) and keep all copies."
        case .touched(let path): "Something used \(path) during the check. Keep all copies and check again."
        }
    }
}

public struct BackupRecoveryPlan: Sendable {
    public let transferID: UUID
    public let index: Int
    public let files: [RecordedBackupFile]
    public let totalBytes: Int64
    let resource: LocalTransferResource
    let originalVolumeID: String?
    let reference: BackupRecoveryReceipt.Reference

    let reviewedImport: ImportedBackup?

    init(imported receipt: PortableBackup, resource: LocalTransferResource, reviewedImport: ImportedBackup? = nil) throws {
        self.reviewedImport = reviewedImport
        reference = .importedReceipt
        totalBytes = try receipt.validate()
        transferID = receipt.transferID
        index = receipt.index
        files = receipt.files
        self.resource = resource
        originalVolumeID = receipt.originalVolume?.uuidString
    }

    public init(record: LocalTransferRecord, index: Int) throws {
        guard record.state == .completed || record.state == .issues, record.verificationMode != .quick,
              record.destinations.indices.contains(index), TransferJournal.hasCompletePlannedResults(record),
              let count = record.plannedFileCounts?[index], count > 0,
              record.results.allSatisfy({ !$0.isUnsupportedSourceEntry }) else { throw BackupRecoveryError.evidence }
        let source = record.resolvedManifestRoot ?? record.runSourceURL ?? record.source.url
        let root = record.resultDestinationURLs[index]
        var selected: [RecordedBackupFile] = []
        var total: Int64 = 0
        var evidence: [String: RecordedBackupFile] = [:]
        for row in TransferJournal.plannedRows(record) {
            try Task.checkCancellation()
            guard let path = row.destinationPath else { throw BackupRecoveryError.evidence }
            if PathContainment.isWithin(path, root: root.path) {
                guard let file = RecordedBackupFile(row: row, source: source, root: root),
                      evidence.updateValue(file, forKey: row.path) == nil else { throw BackupRecoveryError.evidence }
                let (sum, overflow) = total.addingReportingOverflow(file.size)
                guard !overflow else { throw BackupRecoveryError.evidence }
                total = sum
                selected.append(file)
            }
        }
        guard selected.count == count, Set(selected.map(\.path)).count == count else {
            throw BackupRecoveryError.evidence
        }
        for row in TransferJournal.plannedRows(record) {
            guard let file = evidence[row.path], row.size == file.size,
                  row.recordedChecksumBeforeFailure.map({ $0.lowercased() == file.sha256 }) ?? true,
                  row.checksum.map({ $0.lowercased() == file.sha256 }) ?? !row.isVerifiedStatus else {
                throw BackupRecoveryError.evidence
            }
        }
        try SafetyValidator.validatePortableRelativePaths(selected.map(\.path))
        reviewedImport = nil
        reference = .localTransfer
        transferID = record.id
        self.index = index
        files = selected.sorted { $0.path < $1.path }
        totalBytes = total
        resource = record.destinations[index]
        originalVolumeID = record.source.volumeID
    }

    public func check(progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws {
        let access = try resource.beginReadAccess()
        defer { access.release() }
        let root = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
        progress(0, files.count)
        let identities = try revalidate(root, progress: progress)
        if let reviewedImport {
            try reviewedImport.requireCurrent()
            try confirm(root, identities, donor: true)
        }
        try resource.validateIdentity(at: access.url)
        try Task.checkCancellation()
    }

    /// Finder rewrites or removes these when somebody opens or tags something.
    public static func isFinderFile(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == ".DS_Store" || name.hasPrefix("._")
    }

    func revalidate(_ root: PinnedDestinationDirectory,
                    progress: @Sendable (Int, Int) -> Void) throws -> [VerifiedFileIdentity] {
        var identities: [VerifiedFileIdentity] = []
        // Finder rewrites its own files. That must not hide a damaged clip.
        var finderFile: BackupRecoveryError?
        for (index, file) in files.enumerated() {
            do {
                identities.append(try file.read(from: root, at: file.backupPath))
            } catch {
                // A recorded file that is gone is a difference too.
                let cause = error as NSError
                let isGone = cause.domain == NSPOSIXErrorDomain && cause.code == Int(ENOENT)
                let found: any Error = isGone ? BackupRecoveryError.changed(file.path) : error
                guard Self.isFinderFile(file.path), let difference = found as? BackupRecoveryError else { throw found }
                finderFile = finderFile ?? difference
            }
            progress(index + 1, files.count)
        }
        if let finderFile { throw finderFile }
        try confirm(root, identities, donor: true)
        return identities
    }

    func confirm(_ root: PinnedDestinationDirectory, _ identities: [VerifiedFileIdentity], donor: Bool) throws {
        guard identities.count == files.count else { throw BackupRecoveryError.evidence }
        for (file, stamp) in zip(files, identities) {
            try Task.checkCancellation()
            try file.confirmSame(try root.currentRegularFileIdentity(at: donor ? file.backupPath : file.path), as: stamp)
        }
        guard root.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
    }
}
