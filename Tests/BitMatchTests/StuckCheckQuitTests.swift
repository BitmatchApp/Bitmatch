import Foundation
import Testing
@testable import BitMatch

@MainActor
struct StuckCheckQuitTests {
    /// A check that does not stop is not described as a cancelled transfer.
    @Test func quittingDuringAStuckCheckSaysItIsTheCheck() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        try #require(coordinator.beginBackupInspection())
        defer { coordinator.endBackupInspection() }
        let id = try #require(coordinator.activeCheckID)

        await #expect(throws: SharedAppCoordinator.CancellationSettlementError.checkPending) {
            try await coordinator.stopCheckForQuit(id, timeout: .milliseconds(30))
        }

        let error = SharedAppCoordinator.CancellationSettlementError.checkPending
        #expect(error.isWaitingForDrive)
        #expect(error.localizedDescription.contains("stopped the check"))
        #expect(!error.localizedDescription.contains("transfer"))
        #expect(!SharedAppCoordinator.CancellationSettlementError.journalRecordMissing.isWaitingForDrive)
    }
}
