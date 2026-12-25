import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// The last step before a copy starts can be refused because other drive
/// checks fill the worker. Nothing was started, so nothing failed.
@MainActor
@Suite(.serialized)
struct BusyDriveAdmissionTests {
    /// Refuses the reserve step while `isBusy`, as a full worker does.
    private final class Door {
        var isBusy = true
        private(set) var refusals = 0
        func knock() throws {
            guard isBusy else { return }
            refusals += 1
            throw DriveAccessWorker.WorkerError.busy
        }
    }

    @MainActor private struct Setup {
        let folders: CoordinatorFolders
        let operations: RecordingFileOperations
        let coordinator: SharedAppCoordinator
        var journal: LocalTransferJournal { coordinator.transferJournal }
    }

    private func setup(
        worker: DriveAccessWorker? = nil, atReserve: @escaping (UUID) throws -> Void
    ) throws -> Setup {
        let folders = try CoordinatorFolders()
        let operations = RecordingFileOperations()
        return Setup(folders: folders, operations: operations, coordinator: SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL, beforeMarkRunning: atReserve),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(), driveAccessWorker: worker
        ))
    }

    /// The slot is taken exactly as the card is about to start: the first
    /// refusal is planted, and the ones after it come from the full worker.
    @Test func aQueuedCardWaitsForTheSlotThenStartsOnce() async throws {
        let worker = DriveAccessWorker(maxConcurrent: 1, maxQueued: 0, useBlockingThreads: true)
        let gate = DriveWorkerGate()
        var blocker: Task<Void, any Error>?
        let s = try setup(worker: worker) { _ in
            guard blocker == nil else { return }
            blocker = Task { try await worker.perform(mountKey: "other", jobKey: "block") { gate.wait() } }
            throw DriveAccessWorker.WorkerError.busy
        }
        defer { gate.release(); s.folders.cleanup() }
        let id = try s.coordinator.enqueue(source: s.folders.source, destinations: [s.folders.primary])
        s.coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(20)) {
            gate.didEnter && s.coordinator.queueMessage == "Waiting for drive checks…"
        })
        #expect(s.journal.storedRecord(id: id)?.state == .queued)
        #expect(await s.operations.starts.isEmpty)

        gate.release()
        #expect(await waitUntil(timeout: .seconds(20)) {
            await s.operations.starts.count == 1 && !s.coordinator.isOperationInProgress
        })
        #expect(s.journal.records.map(\.id) == [id])
    }

    @Test func aQueuedCardThatNeverGetsASlotStaysQueued() async throws {
        let door = Door()
        let s = try setup { _ in try door.knock() }
        defer { s.folders.cleanup() }
        let heard = HeardAnnouncements(s.coordinator)
        let id = try s.coordinator.enqueue(source: s.folders.source, destinations: [s.folders.primary])
        s.coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(30)) {
            !s.coordinator.queueIsRunning && !s.coordinator.isOperationInProgress
        })
        #expect(door.refusals > 1)
        #expect(s.journal.storedRecord(id: id)?.state == .queued)
        #expect(s.coordinator.queueMessage
            == "Drive checks are busy. The card is still queued. Choose Resume Queue to try again.")
        #expect(s.coordinator.queuePausedRecordID == nil)
        #expect(heard.notices.map(\.title) == ["Queue stopped"])
        #expect(heard.signals == [.attention])

        door.isBusy = false
        s.coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(20)) {
            await s.operations.starts.count == 1 && !s.coordinator.isOperationInProgress
        })
    }

    /// Plant: in `processNextQueuedTransfer`, set only `queueMessage` when the
    /// next card is being edited.
    @Test func aQueueStoppedByAnOpenEditSaysSo() async throws {
        let s = try setup { _ in }
        defer { s.folders.cleanup() }
        let heard = HeardAnnouncements(s.coordinator)
        let id = try s.coordinator.enqueue(source: s.folders.source, destinations: [s.folders.primary])
        try await s.coordinator.editSetupTransferPrepared(id: id)
        s.coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(20)) { !s.coordinator.queueIsRunning })
        #expect(heard.notices == [.queueStopped("Finish editing the next card, then resume the queue.")])
        #expect(heard.signals == [.attention])
        #expect(s.journal.storedRecord(id: id)?.state == .queued)
    }

    @Test func cancellingWhileAQueuedCardWaitsLeavesItQueued() async throws {
        let door = Door()
        let s = try setup { _ in try door.knock() }
        defer { s.folders.cleanup() }
        let id = try s.coordinator.enqueue(source: s.folders.source, destinations: [s.folders.primary])
        s.coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(20)) { door.refusals > 0 })
        try await s.coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
        #expect(!s.coordinator.isOperationInProgress)
        #expect(s.journal.storedRecord(id: id)?.state == .queued)
        #expect(await s.operations.starts.isEmpty)
    }

    private func chooseCard(_ s: Setup) async throws {
        s.coordinator.destinationURLs = [s.folders.primary]
        s.coordinator.sourceURL = s.folders.source
        try #require(await waitUntil(timeout: .seconds(30)) { s.coordinator.transferReadiness.isReady })
    }

    @Test func aDirectStartWaitsForTheSlot() async throws {
        let door = Door()
        let s = try setup { _ in try door.knock() }
        defer { s.folders.cleanup() }
        try await chooseCard(s)
        let run = Task { await s.coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) { door.refusals > 0 })
        door.isBusy = false
        await run.value
        #expect(await s.operations.starts.count == 1)
        #expect(s.journal.records.count == 1)
    }

    /// Plant: in the coordinator's `TransferProgressPresentation.make`, drop
    /// `isStopping`.
    @Test func aCancelledCopySaysStoppingUntilItEnds() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let operations = RecordingFileOperations(blocked: true, reportsStage: .copying)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
        coordinator.destinationURLs = [folders.primary]
        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(30)) { coordinator.transferReadiness.isReady })
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) {
            TransferProgressPresentation.make(coordinator: coordinator).phase == .copying
        })
        coordinator.cancelOperation()
        let stopping = TransferProgressPresentation.make(coordinator: coordinator)
        #expect(stopping.title == "Stopping")
        #expect(stopping.speed == nil && stopping.timeRemaining == nil)
        #expect(!stopping.controls.canCancel && stopping.controls.primary == nil)
        await run.value
        #expect(!coordinator.isStopping)
        #expect(coordinator.transferJournal.records.first?.state == .cancelled)
    }

    @Test func aDirectStartThatNeverGetsASlotIsNotAFailedCopy() async throws {
        let door = Door()
        let s = try setup { _ in try door.knock() }
        defer { s.folders.cleanup() }
        try await chooseCard(s)
        await s.coordinator.startOperation()
        let record = try #require(s.journal.records.first)
        #expect(record.state == .cancelled)
        #expect(record.summary == SharedAppCoordinator.busyStartSummary)
        #expect(await s.operations.starts.isEmpty)
        #expect(!s.coordinator.isOperationInProgress)
    }

    @Test func cancellingADirectStartWhileItWaitsIsNotAFailure() async throws {
        let door = Door()
        let s = try setup { _ in try door.knock() }
        defer { s.folders.cleanup() }
        try await chooseCard(s)
        let run = Task { await s.coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) { door.refusals > 0 })
        s.coordinator.cancelOperation()
        await run.value
        let record = try #require(s.journal.records.first)
        #expect(record.state == .cancelled)
        #expect(record.summary == "You cancelled this transfer.")
        #expect(await s.operations.starts.isEmpty)
    }
}
