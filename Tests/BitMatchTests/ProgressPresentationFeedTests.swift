import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// `SharedAppCoordinator` feeds the smoothed progress model the Mac shows
/// (moved from the Mac-only progress view model).
@MainActor
struct ProgressPresentationFeedTests {
    private func makeCoordinator(_ folders: CoordinatorFolders) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
    }

    private func progress(files: Int, of total: Int, file: String) -> OperationProgress {
        OperationProgress(
            overallProgress: Double(files) / Double(total),
            currentFile: file,
            filesProcessed: files,
            totalFiles: total,
            currentStage: .copying,
            speed: nil)
    }

    /// Plant: in `SharedAppCoordinator.presentProgress`, delete
    /// `presentation.setFileCountTotal(prog.totalFiles)`.
    @Test func engineProgressReachesThePresentation() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = makeCoordinator(folders)

        coordinator.progress = progress(files: 1, of: 4, file: "A.ARW")

        #expect(await waitUntil { coordinator.progressPresentation.fileCountTotal == 4 })
        #expect(coordinator.progressPresentation.fileCountCompleted == 1)
        #expect(coordinator.progressPresentation.currentFileName == "A.ARW")
    }

    /// Plant: in `SharedAppCoordinator.resetForNewOperation`, delete
    /// `progressPresentation.reset()`.
    @Test func newTransferResetsThePresentation() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = makeCoordinator(folders)
        coordinator.progress = progress(files: 2, of: 4, file: "B.ARW")
        coordinator.liveProgress.ioProgress = TransferIOProgress(sequence: 1, destinations: [
            DestinationIOProgress(writtenBytes: 1, readbackBytes: 0,
                                  writeBytesPerSecond: nil, readbackBytesPerSecond: nil,
                                  writeRateWindowStartUptime: nil, readbackRateWindowStartUptime: nil,
                                  lastWriteUptime: nil, lastReadbackUptime: nil)
        ])
        #expect(await waitUntil { coordinator.progressPresentation.fileCountTotal == 4 })

        coordinator.resetForNewOperation()

        #expect(coordinator.progressPresentation.fileCountTotal == 0)
        #expect(coordinator.progressPresentation.currentFileName == nil)
        #expect(coordinator.liveProgress.ioProgress == nil)
        #expect(coordinator.liveProgress.rateFloorUptime == 0)
    }

    /// Plant: in `setupProgressPresentation`, delete
    /// `presentation.startProgressTracking()`.
    @Test func runningOperationDrivesTheSmoothingTimer() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = makeCoordinator(folders)

        coordinator.operationState = .inProgress
        #expect(coordinator.progressPresentation.isTracking)
        #expect(coordinator.progressPresentation.progressMessage == "Preparing")

        coordinator.operationState = .cancelled
        #expect(!coordinator.progressPresentation.isTracking)
    }

    @Test func inactivityCanSurfaceWithoutCallbacksAndResumeStartsAFreshDeadline() async throws {
        let early = progress(files: 1, of: 4, file: "A.ARW")
        let feed = LiveProgressFeed(progress: early, quietInterval: 0.03)
        #expect(await waitUntil { feed.waitingForProgress })
        feed.progress = early
        #expect(feed.waitingForProgress)
        feed.progress = progress(files: 2, of: 4, file: "B.ARW")
        #expect(!feed.waitingForProgress)
        feed.updateActivity(.suspend)
        feed.progress = early
        #expect(feed.activity.lastMovement == nil)
        feed.updateActivity(.resume)
        #expect(!feed.waitingForProgress)
        #expect(await waitUntil { feed.waitingForProgress })
        feed.progress = nil
        #expect(!feed.waitingForProgress)
        #expect(feed.activity.lastMovement == nil)
    }

    @Test func pauseInvalidatesTheLastPerDestinationRateSample() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = makeCoordinator(folders)
        coordinator.operationState = .inProgress
        coordinator.progress = progress(files: 1, of: 4, file: "A.ARW")
        coordinator.operationState = .paused(PauseInfo(
            pausedAt: Date(), currentFile: nil, filesProcessed: 0, totalFiles: 1,
            bytesProcessed: 0, reason: .userRequested
        ))
        let pausedFloor = coordinator.liveProgress.rateFloorUptime
        #expect(pausedFloor > 0)
        #expect(coordinator.liveProgress.activity.lastMovement == nil)
        coordinator.operationState = .resuming
        #expect(coordinator.liveProgress.rateFloorUptime >= pausedFloor)
        #expect(coordinator.liveProgress.activity.lastMovement != nil)
        coordinator.operationState = .cancelled
        #expect(coordinator.liveProgress.activity.lastMovement == nil)
    }
}
