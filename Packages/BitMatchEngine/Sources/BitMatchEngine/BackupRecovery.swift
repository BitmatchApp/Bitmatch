import Foundation
import Darwin

/// Recovery evidence lives beside the journal, never in the original attempt.
/// The export contains no security-scoped bookmarks.
public struct BackupRecoveryReceipt: Identifiable, Codable, Sendable {
    public let id: UUID
    public let transferID: UUID
    public let backupIndex: Int
    public let backupName: String
    /// Older exports lack provenance. Never infer that an imported receipt
    /// is a locally witnessed transfer, or that a recovery read the card.
    public enum Reference: String, Codable, Sendable {
        case localTransfer, importedReceipt
    }
    public let checkedAgainst: Reference?
    public let copiedFromBackup: Bool?
    public let backupVolume: String?
    public let destination: URL
    public let targetVolume: String?
    public let files: [RecordedBackupFile]
    public let startedAt: Date
    public private(set) var donorVerifiedAt: Date?
    public private(set) var outputVerifiedAt: Date?
    public private(set) var publishedAt: Date?
    public private(set) var failure: String?
    public var isComplete: Bool {
        donorVerifiedAt != nil && outputVerifiedAt != nil && publishedAt != nil && failure == nil && !files.isEmpty
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }

    private static func directory(_ journal: URL, _ transferID: UUID) -> URL {
        journal.deletingLastPathComponent().appendingPathComponent("BackupRecovery", isDirectory: true)
            .appendingPathComponent(transferID.uuidString, isDirectory: true)
    }

    public static func history(journal: URL, transferID: UUID) throws -> [Self] {
        try loadHistory(journal: journal, transferID: transferID).attempts
    }

    public static func loadHistory(journal: URL, transferID: UUID) throws -> (attempts: [Self], unreadable: Int) {
        let folder = directory(journal, transferID)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return ([], 0) }
        var attempts: [Self] = []
        var unreadable = 0
        for url in urls where url.pathExtension == "json" {
            try Task.checkCancellation()
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BackupRecoveryError.evidence }
                let receipt = try decoder.decode(Self.self, from: Data(contentsOf: url))
                guard receipt.transferID == transferID, receipt.id.uuidString == url.deletingPathExtension().lastPathComponent
                else { throw BackupRecoveryError.evidence }
                attempts.append(receipt)
            } catch { unreadable += 1 }
        }
        return (attempts.sorted { $0.startedAt > $1.startedAt }, unreadable)
    }

    fileprivate mutating func save(_ journal: URL, phase: BackupRecoveryPlan.Phase? = nil, error: Error? = nil) throws {
        switch phase {
        case .checking: donorVerifiedAt = Date()
        case .copying: outputVerifiedAt = Date()
        case .publishing: publishedAt = Date()
        case nil: break
        }
        if let error {
            failure = error is CancellationError ? "Cancelled. Keep all copies." : error.localizedDescription
            publishedAt = nil
        }
        let folder = Self.directory(journal, transferID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try DurableJSONFile.write(json(), to: folder.appendingPathComponent(id.uuidString + ".json"),
                                  what: "recovery record", folder: "recovery history")
    }
}

extension BackupRecoveryPlan {
    struct UnrecordedFailure: LocalizedError {
        let cause: any Error
        let persistence: any Error
        var errorDescription: String? {
            "\(cause.localizedDescription) Recovery history also couldn’t be saved. \(persistence.localizedDescription)"
        }
    }

    public enum Phase: Sendable { case checking, copying, publishing }
    public typealias Progress = @Sendable (Phase, Int, Int) -> Void

    public func recover(to target: LocalTransferResource, journal: URL,
                        progress: @escaping Progress = { _, _, _ in }) async throws -> BackupRecoveryReceipt {
        try await run(to: target, journal: journal, progress: progress, prove: RecoveryStorage.prove)
    }

    func run(to target: LocalTransferResource, journal: URL,
             progress: @escaping Progress, id: UUID = UUID(),
             prove: @Sendable (String?, URL, URL) throws -> RecoveryStorage) async throws -> BackupRecoveryReceipt {
        let name = "BitMatch Recovery " + id.uuidString
        var receipt = BackupRecoveryReceipt(id: id, transferID: transferID, backupIndex: index,
            backupName: resource.url.lastPathComponent, checkedAgainst: reference, copiedFromBackup: true,
            backupVolume: resource.volumeID,
            destination: target.url.appendingPathComponent(name, isDirectory: true), targetVolume: target.volumeID,
            files: files, startedAt: Date())
        try receipt.save(journal)
        do {
            try Task.checkCancellation()
            let from = try resource.beginReadAccess()
            defer { from.release() }
            let to = try target.beginReadAccess()
            defer { to.release() }
            let proof = try prove(originalVolumeID, from.url, to.url)
            func validateStorage() throws {
                try Task.checkCancellation()
                try resource.validateIdentity(at: from.url)
                try target.validateIdentity(at: to.url)
                guard try prove(originalVolumeID, from.url, to.url) == proof else { throw BackupRecoveryError.storage }
            }
            try await SafetyValidator.validateDestination(to.url, source: from.url)
            try await SafetyValidator.validateAvailableSpace(sourceSizeBytes: totalBytes, destinations: [to.url])
            let donor = try PinnedDestinationDirectory.open(destination: from.url, rootComponents: [], createMissing: false)
            let parent = try PinnedDestinationDirectory.open(destination: to.url, rootComponents: [],
                                                               createMissing: false, forceDirectFinalPublication: true)
            progress(.checking, 0, files.count)
            let checked = try revalidate(donor) { progress(.checking, $0, $1) }
            try reviewedImport?.requireCurrent()
            try receipt.save(journal, phase: .checking)
            try validateStorage()
            guard parent.logicalRootStillMatchesPinnedDirectory(), let reservation = try parent.reserveChild(named: name)
            else { throw BackupRecoveryError.conflict }
            let output = try PinnedDestinationDirectory.open(destination: to.url, rootComponents: [name],
                                                               createMissing: false, forceDirectFinalPublication: true)
            guard try output.reservationIdentity() == reservation else { throw BackupRecoveryError.conflict }
            try output.preparePublication(attemptID: id, sourcePaths: files.map(\.path))
            var written: [VerifiedFileIdentity] = []
            progress(.copying, 0, files.count)
            for (file, identity) in zip(files, checked) {
                try Task.checkCancellation()
                try output.requireIncompletePublicationStatus()
                let stamp = try file.copy(from: donor, identity: identity, to: output)
                written.append(try file.read(from: output, at: file.path, expected: stamp))
                progress(.copying, written.count, files.count)
            }
            func validateFiles() throws {
                try validateStorage()
                try confirm(donor, checked, donor: true)
                try confirm(output, written, donor: false)
                let entries = try output.regularFileMetadata()
                if entries.count != files.count + 1 {
                    // Finder may create its own view state while the folder is open.
                    // Never exempt a recorded file or rely on the filename alone.
                    let recorded = Set(files.map(\.path))
                    var extras = entries.count - files.count - 1
                    for entry in entries where entry.url.lastPathComponent == ".DS_Store" && !recorded.contains(entry.relativePath) {
                        let file = try output.openExistingRegularFile(at: entry.relativePath)
                        let stamp = try file.snapshot()
                        let handle = try file.readingHandle()
                        defer { try? handle.close() }
                        guard try FinderMetadataSelection.isFinderViewFile(fd: handle.fileDescriptor, size: entry.size),
                              file.nameStillMatchesPinnedFile(stamp) else { throw BackupRecoveryError.conflict }
                        extras -= 1
                    }
                    guard extras == 0 else { throw BackupRecoveryError.conflict }
                }
            }
            try validateFiles()
            try receipt.save(journal, phase: .copying)
            progress(.publishing, files.count, files.count)
            try validateFiles()
            try reviewedImport?.requireCurrent()
            try output.requireIncompletePublicationStatus()
            try output.finishPublicationStatus(.filesVerified)
            try output.checkPublicationStatus(.filesVerified)
            try validateFiles()
            try reviewedImport?.requireCurrent()
            try receipt.save(journal, phase: .publishing)
            return receipt
        } catch let cause {
            do { try receipt.save(journal, error: cause) }
            catch {
                if cause is CancellationError { throw cause }
                throw UnrecordedFailure(cause: cause, persistence: error)
            }
            throw cause
        }
    }
}

private extension RecordedBackupFile {
    func copy(from donor: PinnedDestinationDirectory, identity: VerifiedFileIdentity,
              to output: PinnedDestinationDirectory) throws -> VerifiedFileIdentity {
        guard let components = PathContainment.validatedRelativeComponents(path),
              let name = components.last, output.logicalRootStillMatchesPinnedDirectory() else {
            throw BackupRecoveryError.conflict
        }
        let parent = try output.openOrCreateDirectory(at: Array(components.dropLast()))
        defer { _ = Darwin.close(parent) }
        let fd = try PinnedDestinationDirectory.createDirectFinalFile(named: name, relativeTo: parent)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        _ = try read(from: donor, at: backupPath, expected: identity, consume: { data in
            try output.requireIncompletePublicationStatus()
            try handle.write(contentsOf: data)
        })
        try PinnedDestinationDirectory.flushToMedium(fd)
        try PinnedDestinationDirectory.namedFileMatchesOpenFile(fd, named: name, relativeTo: parent)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size == size else { throw BackupRecoveryError.changed(path) }
        try handle.close()
        try PinnedDestinationDirectory.synchronizeDirectory(parent)
        return VerifiedFileIdentity(info)
    }
}
