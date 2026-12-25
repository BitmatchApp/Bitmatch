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

    private func realCopies(_ folders: CoordinatorFolders, _ journal: LocalTransferJournal,
                            operations: (any FileOperationsService)? = nil, worker: DriveAccessWorker? = nil) -> SharedAppCoordinator {
        let pipeline = operations ?? TransferPipeline(
            fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: pipeline),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(), driveAccessWorker: worker)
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
        // A bookmark can follow a renamed folder, so the card is locked instead.
        func setAccess(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folders.source.path)
        }
        try setAccess(0o000)
        defer { try? setAccess(0o755) }
        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(20)) {
            coordinator.queuePausedRecordID == first && !coordinator.queueIsRunning
        })
        try setAccess(0o755)

        _ = try #require(await coordinator.retryTransferPrepared(first))
        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == second }?.state == .completed && !coordinator.isOperationInProgress
        })
    }

    /// A failed card that only History knows.
    private func failedCard(_ source: URL, in folders: CoordinatorFolders, _ journal: LocalTransferJournal) throws -> UUID {
        let id = try journal.enqueue(
            sourceURL: source, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        try journal.fail(id: id, summary: "Backup disconnected", reason: .destinationUnavailable)
        return id
    }

    /// Plant: make `canResumeQueue` return `queueSessionStarted`, or let
    /// `resumeQueue` call `startQueue()`.
    @Test func resumeGoesOnWithOnlyTheRetryThatFoundTheDrivesBusy() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        var isBusy = true
        let journal = LocalTransferJournal(fileURL: folders.journalURL, beforeMarkRunning: { _ in
            if isBusy { throw DriveAccessWorker.WorkerError.busy }
        })
        let old = try failedCard(folders.source, in: folders, journal)
        let coordinator = realCopies(folders, journal)
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)
        #expect(!coordinator.canResumeQueue)
        let retry = try #require(await coordinator.retryTransferPrepared(old))
        try #require(await waitUntil(timeout: .seconds(30)) {
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == retry }?.state == .queued)
        #expect(coordinator.canResumeQueue)

        isBusy = false
        coordinator.resumeQueue()
        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == retry }?.state == .completed
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == waiting }?.state == .queued)
        #expect(!coordinator.canResumeQueue)
    }

    /// Plant, false: in `goOnWithQueue`, always call `startQueue()`. True: in
    /// `enqueueInlineCardPrepared`, drop `retryRunEnded`.
    @Test(arguments: [false, true])
    func aCardAddedWhileARetryRunsAloneIsCopiedWithIt(retryEndsFirst: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let old = try failedCard(folders.source, in: folders, journal)
        let operations = HeldPipeline()
        let worker = DriveAccessWorker(useBlockingThreads: true)
        let coordinator = realCopies(folders, journal, operations: operations, worker: worker)
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)
        let addedCard = try card("added", in: folders)
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let held = try await hold(addedCard, on: worker, with: gate)
        let retry = try #require(await coordinator.retryTransferPrepared(old))
        try #require(await waitUntil(timeout: .seconds(20)) {
            await operations.gate.starts.count == 1 && worker.queuedCount == 0
        })

        let add = Task {
            try await coordinator.enqueueInlineCardPrepared(
                source: addedCard, destinations: [folders.primary], verificationMode: .standard, generateASCMHL: false)
        }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount == 1 })
        if retryEndsFirst {
            await operations.gate.release()
            try #require(await waitUntil(timeout: .seconds(20)) {
                !coordinator.queueIsRunning && !coordinator.isOperationInProgress
            })
        }
        gate.release()
        try await held.value
        try await add.value
        await operations.gate.release()

        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.filter { $0.state == .completed }.count == 2
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == retry }?.state == .completed)
        #expect(journal.records.filter { $0.state == .queued }.map(\.id) == [waiting])
    }

    /// Plant: in `goOnWithQueue`, drop the guard on `wasWaiting`.
    @Test func savingAWaitingCardWhileARetryRunsAloneDoesNotStartIt() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let old = try failedCard(folders.source, in: folders, journal)
        let operations = HeldPipeline()
        let coordinator = realCopies(folders, journal, operations: operations)
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)
        let retry = try #require(await coordinator.retryTransferPrepared(old))
        try #require(await waitUntil(timeout: .seconds(20)) { await operations.gate.starts.count == 1 })
        try await coordinator.editSetupTransferPrepared(id: waiting)
        try #require(await waitUntil(timeout: .seconds(20)) { coordinator.transferReadiness.isReady })
        _ = try await coordinator.enqueueSelectionPrepared()
        await operations.gate.release()

        #expect(await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == retry }?.state == .completed
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == waiting }?.state == .queued)
    }

    /// Plant: in `startQueue(only:)`, empty `retriesRunAlone` in place of the
    /// intersection.
    @Test func aStoppedRunOfRetriesKeepsTheOtherRetry() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let old = try failedCard(folders.source, in: folders, journal)
        let otherOld = try failedCard(card("other", in: folders), in: folders, journal)
        let operations = HeldPipeline()
        let coordinator = realCopies(folders, journal, operations: operations)
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)
        let first = try #require(await coordinator.retryTransferPrepared(old))
        try #require(await waitUntil(timeout: .seconds(20)) { await operations.gate.starts.count == 1 })
        let other = try #require(await coordinator.retryTransferPrepared(otherOld))
        coordinator.cancelOperation()
        try #require(await waitUntil(timeout: .seconds(20)) {
            !coordinator.isOperationInProgress && journal.records.first { $0.id == first }?.state == .cancelled
        })
        #expect(journal.records.first { $0.id == other }?.state == .queued)

        let again = try #require(await coordinator.retryTransferPrepared(first))
        #expect(await waitUntil(timeout: .seconds(30)) {
            [again, other].allSatisfy { id in journal.records.first { $0.id == id }?.state == .completed }
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == waiting }?.state == .queued)
    }

    /// Plant: in `notifyIfTransferEnded`, let `isQueued` go by whether
    /// `retriesRunAlone` has this card.
    @Test func aCopyThatEndsBeforeARetryRunsAloneStillGetsItsNotice() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let old = try failedCard(folders.source, in: folders, journal)
        let operations = HeldPipeline()
        let coordinator = realCopies(folders, journal, operations: operations)
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = true
        coordinator.generalSettings.notifyForEachCardInQueue = false
        var notices: [TransferFinishNotice] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = false
        coordinator.destinationURLs = [folders.primary]
        coordinator.sourceURL = try card("direct", in: folders)
        try #require(await waitUntil(timeout: .seconds(20)) { coordinator.transferReadiness.isReady })
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) { await operations.gate.starts.count == 1 })
        let waiting = try coordinator.enqueue(source: card("next", in: folders), destinations: [folders.primary],
                                              verificationMode: .standard, generateASCMHL: false)
        _ = try #require(await coordinator.retryTransferPrepared(old))
        await operations.gate.release()
        await run.value

        #expect(await waitUntil(timeout: .seconds(30)) {
            notices.map(\.kind) == [.standaloneFinish, .standaloneFinish]
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
        #expect(journal.records.first { $0.id == waiting }?.state == .queued)
    }
}
