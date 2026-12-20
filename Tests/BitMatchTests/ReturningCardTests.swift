#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation
import Testing
import CryptoKit
@testable import BitMatch
import BitMatchEngine

@MainActor
struct ReturningCardTests {
    @Test func sourceChangesAreNotPresentedAsPermissionFailures() {
        guard case .changed = ReturningCardCheck.failurePhase(BackupRecoveryError.conflict),
              case .busy = ReturningCardCheck.failurePhase(DriveAccessWorker.WorkerError.busy),
              case .unavailable = ReturningCardCheck.failurePhase(BackupRecoveryError.storage) else {
            Issue.record("Recheck advice must distinguish changes, a busy drive and lost access.")
            return
        }
    }

    @Test func coverageLabelsUseTheNumberShownOnTheBackupRow() {
        #expect(ReturningCardPanel.stageTitle(.backup(2)) == "Checking backup 3…")
        #expect(ReturningCardPanel.sourceDriveWarning([1]).contains("Folder 2 appears"))
        #expect(ReturningCardPanel.sharedDriveWarning([0, 2]).contains("share a drive"))
        #expect(ReturningCardPanel.additions(1).hasPrefix("1 file "))
        #expect(ReturningCardPanel.additions(3).hasPrefix("3 files "))
    }

    @Test func automaticCheckRespectsStopAndNeverRestartsOnFocus() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(),
            source: try .init(url: folders.source), destinations: [try .init(url: folders.primary)],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        record.state = .completed
        let check = ReturningCardCheck(worker: DriveAccessWorker())
        let first = ReturningCardCheck.Selection(source: record.source, record: record, generation: 1)
        check.start(first, automatic: true)
        #expect(check.key == first.key)
        check.suspendForBackground()
        check.start(first, automatic: true)
        #expect(check.key == nil)
        guard case .stale = check.phase else {
            Issue.record("Returning to a suspended check must explicitly request a recheck.")
            return
        }
        check.start(first, automatic: true, reconnected: true)
        #expect(check.key == first.key)
        check.stopByUser()
        check.start(first, automatic: true, reconnected: true)
        #expect(check.key == nil)
        let newSelection = ReturningCardCheck.Selection(source: record.source, record: record, generation: 2)
        check.start(newSelection, automatic: true)
        #expect(check.key == newSelection.key)
        check.stop()
    }

    @Test func returningCardUsesTheActualSetupScanAndNeverWritesHistory() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        let history = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: history, projectStore: InMemoryPhotographerJobStore(), defaults: f.defaults)
        let check = coordinator.returningCardCheck
        defer { check.stop() }
        let clip = f.source.appendingPathComponent("A.ARW")
        let output = f.primary.appendingPathComponent("card/A.ARW")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: clip, to: output)
        let digest = SHA256.hash(data: try Data(contentsOf: clip)).map { String(format: "%02x", $0) }.joined()
        let id = try history.enqueue(sourceURL: f.source, destinationURLs: [f.primary],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try history.markRunning(id: id)
        try history.recordPlan(id: id, fileCounts: [1])
        try history.finish(id: id, results: [ResultRow(
            path: clip.path, status: ResultOutcome.verified.statusText, size: 4, checksum: digest,
            destination: f.primary.lastPathComponent, destinationPath: output.path
        )], summary: "Verified", hadIssues: false, liveCheck: LiveCardCheck { _, _ in true })
        let before = try Data(contentsOf: f.journalURL)
        try Data().write(to: f.source.appendingPathComponent("empty.wav"))
        try Data("take".utf8).write(to: f.source.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = f.source
        try #require(await waitUntil(timeout: .seconds(15)) { coordinator.coveragePrompt != nil })
        #expect(coordinator.sourceFolderInfo?.emptyRecordings.count == 1)
        guard case .previous(let selection) = coordinator.coveragePrompt else {
            Issue.record("Same folder did not match the previous transfer")
            return
        }
        #expect(selection.record.id == id)
        check.start(selection, automatic: true)
        try #require(await waitUntil(timeout: .seconds(15)) {
            if case .finished = check.phase { return true }
            return false
        })
        guard case .finished(let result) = check.phase else { return }
        #expect(result.sourceCount == 3)
        #expect(result.withoutMatch?.sorted() == ["B.ARW", "empty.wav"])
        #expect(result.backups.first?.matched == 1)
        #expect(result.sourceDifferences.contains { $0.reason == .emptyRecording })
        #expect(result.sourceDifferences.contains { $0.reason == .unrecorded })
        #expect(try Data(contentsOf: f.journalURL) == before)
        #expect(!coordinator.isOperationInProgress)
        coordinator.sourceURL = f.secondary
        #expect(check.key == nil)
        try #require(await waitUntil(timeout: .seconds(15)) {
            if case .noLocalMatch = coordinator.coveragePrompt { return true }
            return false
        })
    }
}
#endif
