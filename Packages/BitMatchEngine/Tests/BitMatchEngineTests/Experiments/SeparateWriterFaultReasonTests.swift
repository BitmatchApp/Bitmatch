#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Darwin
import Foundation
import Testing
@testable import BitMatchEngine

/// A backup that drops out mid-file says so however the backups are written,
/// so a verified retry is not held back by an unexplained row.
@Suite(.serialized)
struct SeparateWriterFaultReasonTests {
    private struct Unknown: Error {}

    private func makeFolders(backups count: Int) throws -> (root: URL, source: URL, backups: [URL]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-lane-fault-\(UUID().uuidString)")
        let source = root.appendingPathComponent("SOURCE")
        let backups = (1...count).map { root.appendingPathComponent("DEST_\($0)") }
        for folder in [source] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        // More than one 4 MiB block, or the separate lanes are not used.
        try Data(repeating: 0x37, count: 9 * 1024 * 1024 + 17).write(to: source.appendingPathComponent("A.mov"))
        return (root, source, backups)
    }

    private func copy(_ source: URL, to backups: [URL], policy: OffloadBuffering,
                      hooks: DestinationWriter.FanOutHooks) async throws -> FileOperation {
        var settings = CameraLabelSettings()
        settings.offloadBuffering = policy
        return try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
            .performFileOperation(sourceURL: source, destinationURLs: backups, verificationMode: .standard,
                                  settings: settings, progressCallback: { _ in }, onFileResult: nil)
    }

    private func saved(_ operation: FileOperation, source: URL, backups: [URL],
                       state: LocalTransferState, retryOf: UUID? = nil) throws -> LocalTransferRecord {
        var record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: try backups.map { try LocalTransferResource(url: $0) },
            verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(),
            generateASCMHL: false, retryOf: retryOf)
        record.state = state
        record.results = TransferCompletion.rows(from: operation)
        return record
    }

    /// Plant: hand the raw write error to `onError` in the separate lanes.
    /// Cascading writes the first backup alone, so it needs two more.
    @Test(arguments: [OffloadBuffering.independent, .cascade])
    func aBackupLostMidFileIsNamedAndACleanRetryIsNotHeldBack(policy: OffloadBuffering) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, source, backups) = try makeFolders(backups: policy == .cascade ? 3 : 2)
            defer { try? FileManager.default.removeItem(at: root) }
            let lost = backups.count - 1
            let first = try await copy(source, to: backups, policy: policy, hooks: .init(beforeWrite: { index, _, block in
                if index == lost, block == 1 { throw POSIXError(.ENXIO) }
            }))
            #expect(first.results.filter { !$0.success }.map(\.failureReason)
                == [ResultFailureReason.destinationUnavailable.rawValue])
            #expect(first.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == lost)

            // A retry always copies the ordinary way.
            let second = try await copy(source, to: backups, policy: .ordinary, hooks: .init())
            #expect(second.results.count == backups.count)
            #expect(second.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
            let earlier = try saved(first, source: source, backups: backups, state: .issues)
            let retry = try saved(second, source: source, backups: backups, state: .completed, retryOf: earlier.id)
            #expect(SourceFaultLineage.assess(for: retry, in: [retry, earlier]) == .noFaultObserved)
        }
    }

    /// Plant: call every error a lane reports a lost drive.
    @Test func anUnknownLaneErrorStaysUnexplained() async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, source, backups) = try makeFolders(backups: 2)
            defer { try? FileManager.default.removeItem(at: root) }
            let operation = try await copy(source, to: backups, policy: .independent, hooks: .init(beforeWrite: { index, _, block in
                if index == 1, block == 1 { throw Unknown() }
            }))
            #expect(operation.results.filter { !$0.success }.map(\.failureReason) == [nil])
        }
    }
}
#endif
