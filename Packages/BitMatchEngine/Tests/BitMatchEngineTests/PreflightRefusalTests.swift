#if os(macOS)
import Foundation
import Testing
@testable import BitMatchEngine

/// What a refusal before copying says, and what a later retry may conclude
/// about the card from it.
struct PreflightRefusalTests {
    private func reason(_ error: any Error) -> String? {
        (error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-preflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func record(in root: URL, retryOf: UUID? = nil) throws -> LocalTransferRecord {
        let folders = try ["card", "backup"].map { name in
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return try LocalTransferResource(url: url)
        }
        return LocalTransferRecord(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            source: folders[0], destinations: [folders[1]],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(), generateASCMHL: false, retryOf: retryOf)
    }

    private func assessRetry(after error: any Error) throws -> SourceFaultLineage.Assessment {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var first = try record(in: root)
        first.state = .interrupted
        first.failureReason = reason(error)
        var retry = try record(in: root, retryOf: first.id)
        retry.state = .completed
        return SourceFaultLineage.assess(for: retry, in: [retry, first])
    }

    @Test func aBackupRefusalDoesNotHoldAGoodRetry() throws {
        let full = FileOperationError.insufficientSpace("/Volumes/RAID_B", available: 1, required: 2)
        let unwritable = FileOperationError.destinationNotWritable("/Volumes/RAID_B")
        #expect(reason(full) == ResultFailureReason.outOfSpace.rawValue)
        #expect(reason(unwritable) == ResultFailureReason.destinationUnavailable.rawValue)
        #expect(try assessRetry(after: full) == .noFaultObserved)
        #expect(try assessRetry(after: unwritable) == .noFaultObserved)
    }

    @Test func cardAndUnknownRefusalsStillHoldARetry() throws {
        let errors: [FileOperationError] = [
            .sourceNotFound("/Volumes/A001"), .sourceNotDirectory("/Volumes/A001"),
            .unsafeOperation("Something else."), .symlinkLoop("/Volumes/A001"), .operationAlreadyInProgress,
        ]
        for error in errors {
            #expect(reason(error) == nil)
            #expect(try assessRetry(after: error) == .lineageIncomplete([]))
        }
    }

    private func pipelineError(source: URL, destination: URL) async -> (any Error)? {
        await FileOperationsTestLock.shared.run {
            do {
                _ = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .performFileOperation(
                        sourceURL: source, destinationURLs: [destination], verificationMode: .standard,
                        settings: CameraLabelSettings(), estimatedTotalBytes: nil,
                        progressCallback: { _ in }, onFileResult: nil)
                return nil
            } catch { return error }
        }
    }

    @Test func onlyAMissingBackupIsNamedAsTheBackupsFault() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD", isDirectory: true)
        let backup = root.appendingPathComponent("RAID_B", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: card.appendingPathComponent("clip.bin"))

        let missingBackup = try #require(await pipelineError(source: card, destination: backup))
        #expect(reason(missingBackup) == ResultFailureReason.destinationUnavailable.rawValue)
        #expect(missingBackup.localizedDescription.contains("RAID_B"))

        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let missingCard = try #require(await pipelineError(
            source: root.appendingPathComponent("GONE", isDirectory: true), destination: backup))
        #expect(reason(missingCard) == nil)
    }

    @Test func messagesNameTheDriveOrCardAndTheNextStep() {
        func text(_ error: FileOperationError) -> String { (error as any Error).localizedDescription }
        #expect(text(.insufficientSpace("/Volumes/RAID_B/Dailies", available: 40.1, required: 64.2))
            == "RAID_B doesn’t have enough room. It has 40.1 GB free, and this copy needs 64.2 GB. Free up space or choose another backup location.")
        #expect(text(.destinationNotWritable("/Users/test/Backups"))
            == "BitMatch can’t write to Backups. Check that it’s connected and not read-only, or choose another backup location.")
        #expect(text(.sourceNotFound("/Volumes/A001")) == "BitMatch can’t find A001. Reconnect it and try again.")
        #expect(text(.sourceNotDirectory("/Volumes/SSD/clip.mov")) == "clip.mov isn’t a folder. Choose a card or folder.")
    }

    @Test func guidanceIsShownWithoutAPrefix() {
        let message = "BitMatch is already preparing this card. You can still change the cards after it."
        #expect((FileOperationError.unsafeOperation(message) as any Error).localizedDescription == message)
    }
}
#endif
