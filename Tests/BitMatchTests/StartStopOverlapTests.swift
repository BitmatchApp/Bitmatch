import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// A start, a stop, a check and the queue that meet at the same moment.
@MainActor
@Suite(.serialized)
struct StartStopOverlapTests {
    /// Holds one folder's drive until the test lets it go.
    private func hold(_ url: URL, on worker: DriveAccessWorker, with gate: DriveWorkerGate) async throws -> Task<Void, Error> {
        let held = Task {
            try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: url), jobKey: "test.hold") { gate.wait() }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })
        return held
    }

    /// Plant: in `isModeSwitchLocked`, drop `pendingStart != nil`.
    @Test func theTabsStayWhileAProjectCardStarts() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let held = try await hold(fixture.folders.primary, on: coordinator.selectionWorker, with: gate)

        let start = Task { await coordinator.startProjectOperation() }
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.isPreparingTransferStart })
        coordinator.switchMode(to: .compareFolders)
        #expect(coordinator.currentMode == .copyAndVerify)

        gate.release()
        try await held.value
        _ = await start.value
        #expect(await fixture.waitUntilIdle())
        #expect(!coordinator.isModeSwitchLocked)
    }

    /// Plant: in `executeOperation`, do not set `currentMode`.
    @Test func aRunningCopyIsNeverShownAsACheck() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.currentMode = .compareFolders

        let run = Task { await coordinator.startOperation() }
        #expect(await waitUntil(timeout: .seconds(20)) { await fixture.operations.starts.count == 1 })
        #expect(coordinator.currentMode == .copyAndVerify)
        #expect(TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: coordinator.isOperationInProgress, queueIsRunning: coordinator.queueIsRunning,
            isCopyAndVerifyMode: coordinator.currentMode == .copyAndVerify,
            lastOperationWasCompare: coordinator.lastOperationWasCompare))

        await fixture.operations.release()
        await run.value
    }

    /// Plant: in `compareFolders`, drop the guard on `queueIsRunning`.
    @Test func aCheckDoesNotStartWhileAQueuedCardIsPrepared() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let operations = RecordingFileOperations(blocked: true)
        let worker = DriveAccessWorker(useBlockingThreads: true)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(), driveAccessWorker: worker)
        try coordinator.enqueue(source: folders.source, destinations: [folders.primary],
                                verificationMode: .standard, generateASCMHL: false)
        let left = folders.root.appendingPathComponent("left", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        coordinator.currentMode = .compareFolders
        coordinator.leftURL = left
        coordinator.rightURL = folders.secondary
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let held = try await hold(folders.source, on: worker, with: gate)

        coordinator.startQueue()
        let check = Task { await coordinator.compareFolders() }
        await waitUntil(timeout: .milliseconds(500)) { coordinator.activeCheckID != nil }
        #expect(coordinator.activeCheckID == nil)
        #expect(!coordinator.isOperationInProgress)

        gate.release()
        try await held.value
        await check.value
        #expect(coordinator.lastCompareEnd == nil)
        #expect(await waitUntil(timeout: .seconds(20)) { await operations.starts.count == 1 })
        coordinator.cancelOperation()
        #expect(await waitUntil(timeout: .seconds(20)) { !coordinator.isOperationInProgress })
    }

    /// Plant: in `cancelOperation`, choose the check by `currentMode`.
    @Test func stopReachesARunningCheckWhateverTabIsShown() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.currentMode = .compareFolders
        coordinator.leftURL = fixture.folders.source
        coordinator.rightURL = fixture.folders.secondary
        coordinator.checkAgainst = .anotherFolder
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let held = try await hold(fixture.folders.secondary, on: coordinator.selectionWorker, with: gate)

        let check = Task { await coordinator.compareFolders() }
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.activeCheckID != nil })
        coordinator.currentMode = .copyAndVerify
        coordinator.cancelOperation()
        gate.release()
        try await held.value
        await check.value
        #expect(coordinator.lastCompareEnd == .cancelled)
    }

    private func realCopies(_ folders: CoordinatorFolders, _ journal: LocalTransferJournal) -> SharedAppCoordinator {
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
        coordinator.reportSettings.makeReport = false
        return coordinator
    }

    private func card(_ name: String, in folders: CoordinatorFolders) throws -> URL {
        let url = folders.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: url.appendingPathComponent("\(name).ARW"))
        return url
    }

    /// Plant: in `runRetry`, always call `startQueue()`; the waiting card is
    /// copied too, and before the retry.
    @Test func aRetryFromHistoryLeavesCardsNobodyStarted() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let old = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        try journal.fail(id: old, summary: "Backup disconnected", reason: .destinationUnavailable)
        let coordinator = realCopies(folders, journal)
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = true
        var notices: [TransferFinishNotice] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        try #require(!coordinator.queueSessionRecordIDs.contains(old))
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)

        let retry = try #require(await coordinator.retryTransferPrepared(old))
        #expect(coordinator.stagedSetupTransfers.map(\.id) == [retry, waiting])
        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == retry }?.state == .completed
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == waiting }?.state == .queued)
        #expect(!coordinator.queueSessionStarted)
        #expect(await waitUntil(timeout: .seconds(20)) { notices.map(\.kind) == [.standaloneFinish] })

        coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == waiting }?.state == .completed && !coordinator.isOperationInProgress
        })
    }

    /// Plant: in `runRetry`, set `isOnItsOwn` to true.
    @Test func aRetryInAStartedQueueStillGoesOnToTheNextCard() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = realCopies(folders, journal)
        let first = try coordinator.enqueue(source: folders.source, destinations: [folders.primary],
                                            verificationMode: .standard, generateASCMHL: false)
        let second = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                             verificationMode: .standard, generateASCMHL: false)
        let away = folders.root.appendingPathComponent("unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: folders.source, to: away)
        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(20)) {
            coordinator.queuePausedRecordID == first && !coordinator.queueIsRunning
        })
        try FileManager.default.moveItem(at: away, to: folders.source)

        _ = try #require(await coordinator.retryTransferPrepared(first))
        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == second }?.state == .completed && !coordinator.isOperationInProgress
        })
    }
}
