import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
@Suite(.serialized)
struct MainScreenQueueTests {
    @Test func buttonAndCommandRouteAStagedBatchThroughSetupFirst() {
        let buttonRoute = SetupStartPolicy.startsSetupBatch(
            stagedCardCount: 1, hasComposerCard: true, isOperationInProgress: false
        )
        let commandRoute = SetupStartPolicy.startsSetupBatch(
            stagedCardCount: 1, hasComposerCard: true, isOperationInProgress: false
        )
        #expect(buttonRoute)
        #expect(commandRoute)
        #expect(SetupStartPolicy.startsSetupBatch(
            stagedCardCount: 0, hasComposerCard: true, isOperationInProgress: false
        ))
        #expect(!SetupStartPolicy.startsSetupBatch(
            stagedCardCount: 0, hasComposerCard: false, isOperationInProgress: false
        ))
    }

    @Test func selectionKeepsBackupsAndSnapshotsCurrentSettings() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .paranoid
        coordinator.generateASCMHL = false
        coordinator.cameraLabelSettings.label = "Camera B"
        coordinator.reportSettings.projectName = "Night shoot"
        coordinator.reportSettings.makeReport = false
        let backups = coordinator.destinationURLs

        _ = try await coordinator.enqueueSelectionPrepared()

        let record = try #require(coordinator.transferJournal.records.first)
        #expect(record.verificationMode == .paranoid)
        #expect(!record.generateASCMHL)
        #expect(record.cameraSettings.label == "Camera B")
        #expect(record.reportSettings.projectName == "Night shoot")
        #expect(!record.reportSettings.makeReport)
        #expect(coordinator.sourceURL == nil)
        #expect(coordinator.destinationURLs == backups)
        #expect(coordinator.verificationMode == .paranoid)
        #expect(!coordinator.generateASCMHL)
        #expect(coordinator.cameraLabelSettings.label == "Camera B")
        #expect(coordinator.reportSettings.projectName == "Night shoot")
        #expect(!coordinator.reportSettings.makeReport)
        #expect(coordinator.queuedCardCount == 1)
        let access = try coordinator.transferJournal.prepareToRun(id: record.id)
        defer { access.release() }
        #expect(access.sourceURL.resolvingSymlinksInPath() == fixture.folders.source.resolvingSymlinksInPath())
    }

    enum Dismissal: CaseIterable, Sendable { case clearAll, removeOne, removePaused }

    @Test(arguments: Dismissal.allCases)
    func laterAttemptKeepsItsRunPositionAndClearsWithItsEarlierAttempts(_ dismissal: Dismissal) async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let app = fixture.coordinator
        let first = fixture.folders.source
        let other = fixture.folders.root.appendingPathComponent("second-card", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("B".utf8).write(to: other.appendingPathComponent("B.RAW"))
        let journal = app.transferJournal
        func enqueue(_ source: URL) throws -> UUID {
            try app.enqueue(source: source, destinations: [fixture.folders.primary])
        }
        func stop(_ id: UUID) throws {
            try journal.markRunning(id: id)
            try journal.finish(id: id, results: [], summary: "Interrupted", hadIssues: true)
        }
        let failed = try enqueue(first)
        try stop(failed)
        let next = try enqueue(other)
        let later = try enqueue(first)
        let queue = app.queuePresentation
        #expect(queue.rows.filter(\.isEditable).map(\.id) == [next, later])
        #expect(queue.rows.first(where: { $0.id == later })?.earlierAttemptIDs == [failed])
        try stop(later)
        switch dismissal {
        case .clearAll: app.clearFinishedQueueRows()
        case .removeOne: try app.removeFinishedQueueRow(later)
        case .removePaused:
            app.pauseQueueAttempt(recordID: later, message: "Interrupted")
            try app.removePausedCardFromQueue(later)
            #expect(!app.queueIsRunning)
            #expect(app.queuePausedRecordID == nil)
        }
        #expect(app.queuePresentation.rows.map(\.id) == [next])
        #expect(app.queueSessionRecordOrder == [next])
        let saved = try #require(journal.loadQueueSession()?.restored(against: journal.records))
        #expect(saved.recordIDs == [next])
        #expect(saved.pausedRecordID == nil)
        #expect(Set(journal.records.map(\.id)) == Set([failed, next, later]))
    }

    @Test func clearFinishedRemovesOnlySessionRowsAndKeepsHistory() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        #expect(await waitUntil { coordinator.canEnqueueSelection })
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.transferJournal.records.first?.id)
        try coordinator.transferJournal.markRunning(id: id)
        let result = ResultRow(
            path: fixture.folders.source.appendingPathComponent("A.RAW").path,
            status: ResultOutcome.verified.statusText,
            size: 4,
            checksum: "abc",
            destination: "Primary",
            destinationPath: fixture.folders.primary.appendingPathComponent("A.RAW").path
        )
        try coordinator.transferJournal.finish(
            id: id, results: [result], summary: "Verified", hadIssues: false
        )
        let waitingSource = fixture.folders.root.appendingPathComponent("waiting-card", isDirectory: true)
        try FileManager.default.createDirectory(at: waitingSource, withIntermediateDirectories: true)
        try Data("waiting".utf8).write(to: waitingSource.appendingPathComponent("B.RAW"))
        let waitingID = try coordinator.enqueue(
            source: waitingSource, destinations: [fixture.folders.primary]
        )

        #expect(coordinator.queuePresentation.rows.map(\.id) == [id, waitingID])
        #expect(coordinator.queuePresentation.showsClearFinished)
        coordinator.clearFinishedQueueRows()

        #expect(coordinator.queuePresentation.rows.map(\.id) == [waitingID])
        #expect(!coordinator.queuePresentation.showsClearFinished)
        #expect(coordinator.transferJournal.records.contains { $0.id == id })
        #expect(coordinator.transferJournal.records.contains { $0.id == waitingID })
    }

    @Test func removeFinishedRemovesOnlyThatSessionRowAndKeepsHistory() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let finishedID = try #require(coordinator.transferJournal.records.first?.id)
        try coordinator.transferJournal.markRunning(id: finishedID)
        try coordinator.transferJournal.finish(
            id: finishedID,
            results: [],
            summary: "Interrupted",
            hadIssues: true
        )
        let waitingSource = fixture.folders.root.appendingPathComponent("waiting-card", isDirectory: true)
        try FileManager.default.createDirectory(at: waitingSource, withIntermediateDirectories: true)
        try Data("waiting".utf8).write(to: waitingSource.appendingPathComponent("B.RAW"))
        let waitingID = try coordinator.enqueue(
            source: waitingSource,
            destinations: [fixture.folders.primary]
        )

        try coordinator.removeFinishedQueueRow(finishedID)

        #expect(coordinator.queuePresentation.rows.map(\.id) == [waitingID])
        #expect(coordinator.transferJournal.records.contains { $0.id == finishedID })
        #expect(coordinator.transferJournal.records.contains { $0.id == waitingID })
    }

    @Test func runningTransferCannotBeRemovedFromSessionList() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let live = Task { await coordinator.startOperation() }
        #expect(await waitUntil { await fixture.operations.starts.count == 1 })
        let runningID = try #require(coordinator.queuePresentation.rows.first?.id)

        #expect(throws: FileOperationError.self) {
            try coordinator.removeFinishedQueueRow(runningID)
        }
        #expect(coordinator.queuePresentation.rows.map(\.id) == [runningID])
        #expect(coordinator.transferJournal.records.contains { $0.id == runningID })

        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        await live.value
    }

    private func makeCoordinatorWithPausedRunningCard() async throws
        -> (SharedProjectFixture, SharedAppCoordinator, UUID, Task<Void, Never>) {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let live = Task { await coordinator.startOperation() }
        #expect(await waitUntil { await fixture.operations.starts.count == 1 })
        let id = try #require(coordinator.queuePresentation.rows.first?.id)
        // The journal still says running while the queue is paused on this card.
        coordinator.pauseQueueAttempt(recordID: id, message: "Stopped unexpectedly")
        return (fixture, coordinator, id, live)
    }

    /// A completed, verified card whose source folder is still on disk.
    private func makeCoordinatorWithSafeMountedCard() async throws
        -> (SharedProjectFixture, SharedAppCoordinator, LocalTransferRecord) {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        let coordinator = fixture.coordinator
        let journal = coordinator.transferJournal
        let id = try journal.enqueue(
            sourceURL: fixture.folders.source, destinationURLs: [fixture.folders.primary],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: false
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let backup = fixture.folders.primary
        try journal.finish(
            id: id,
            results: [ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText,
                                size: 4, checksum: "abc", destination: backup.lastPathComponent,
                                destinationPath: backup.appendingPathComponent("clip.mov").path)],
            summary: "Verified", hadIssues: false, liveCheck: LiveCardCheck { _, _ in true }
        )
        let record = try #require(journal.records.first { $0.id == id })
        return (fixture, coordinator, record)
    }

    private actor EjectGate {
        var calls = 0
        private var continuation: CheckedContinuation<Void, Never>?
        func suspend() async { calls += 1; await withCheckedContinuation { continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
        func noteCall() { calls += 1 }
    }

    @Test func aSecondEjectOfTheSameCardIsIgnoredWhileTheFirstRuns() async throws {
        let (fixture, coordinator, record) = try await makeCoordinatorWithSafeMountedCard()
        defer { fixture.folders.cleanup() }
        let gate = EjectGate()
        let first = Task { await coordinator.ejectQueueSource(record.id, using: { _ in await gate.suspend(); return nil }) }
        // The flag is claimed before the first await (the journal prepare), so it
        // is set as soon as the first call has run to its first suspension; a
        // second call can never slip in during prepare.
        for _ in 0..<200 where await gate.calls < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(await gate.calls == 1)
        #expect(coordinator.ejectingQueueSourceIDs.contains(record.id))
        let second = await coordinator.ejectQueueSource(record.id, using: { _ in await gate.noteCall(); return nil })
        #expect(second == nil)
        #expect(await gate.calls == 1)
        #expect(coordinator.ejectingQueueSourceIDs.contains(record.id))
        await gate.release()
        #expect(await first.value == nil)
        #expect(coordinator.ejectedQueueSourceIDs.contains(record.id))
        #expect(!coordinator.ejectingQueueSourceIDs.contains(record.id))
    }

    @Test func aFailedEjectClearsRemovedEvenIfTheVolumeVanishedFirst() async throws {
        let (fixture, coordinator, record) = try await makeCoordinatorWithSafeMountedCard()
        defer { fixture.folders.cleanup() }
        let volumeID = try #require(record.source.volumeID)
        let error = await coordinator.ejectQueueSource(record.id, using: { _ in
            await MainActor.run {
                coordinator.markQueueSourceRemoved(volumeID: volumeID)
                #expect(coordinator.removedQueueSourceIDs.contains(record.id))
                #expect(coordinator.liveVerdictHold(record.id) == .notConnected)
            }
            return "Busy"
        })
        #expect(error == "Busy")
        #expect(!coordinator.removedQueueSourceIDs.contains(record.id))
        #expect(!coordinator.ejectedQueueSourceIDs.contains(record.id))
    }

    @Test func removalDuringEjectOnlyBecomesNeutralAfterEjectSucceeds() async throws {
        let (fixture, coordinator, record) = try await makeCoordinatorWithSafeMountedCard()
        defer { fixture.folders.cleanup() }
        let volumeID = try #require(record.source.volumeID)
        let error = await coordinator.ejectQueueSource(record.id) { _ in
            await MainActor.run {
                coordinator.markQueueSourceRemoved(volumeID: volumeID)
                #expect(coordinator.liveVerdictHold(record.id) == .notConnected)
                #expect(!coordinator.hasLiveCardCheck(record.id))
            }
            return nil
        }
        #expect(error == nil)
        #expect(coordinator.removedQueueSourceIDs.contains(record.id))
        #expect(coordinator.liveVerdictHold(record.id) == .ejected)
        #expect(!coordinator.hasLiveCardCheck(record.id))
    }

    @Test func ejectMarksEjectingThenEjectedThenRemoved() async throws {
        let (fixture, coordinator, record) = try await makeCoordinatorWithSafeMountedCard()
        defer { fixture.folders.cleanup() }
        let error = await coordinator.ejectQueueSource(record.id, using: { _ in nil })
        #expect(error == nil, "\(error ?? "")")
        #expect(coordinator.ejectedQueueSourceIDs.contains(record.id))
        #expect(!coordinator.ejectingQueueSourceIDs.contains(record.id))
        let volumeID = try #require(record.source.volumeID)
        coordinator.markQueueSourceRemoved(volumeID: "some-other-volume")
        #expect(!coordinator.removedQueueSourceIDs.contains(record.id))
        coordinator.markQueueSourceRemoved(volumeID: volumeID)
        #expect(coordinator.removedQueueSourceIDs.contains(record.id))
    }

    private func finishLiveRun(_ fixture: SharedProjectFixture, _ coordinator: SharedAppCoordinator,
                               _ live: Task<Void, Never>) async {
        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        await live.value
        fixture.folders.cleanup()
    }

    @Test func removingPausedCardWorksWhileItsRecordIsStillRunning() async throws {
        let (fixture, coordinator, id, live) = try await makeCoordinatorWithPausedRunningCard()
        try coordinator.removePausedCardFromQueue(id)
        #expect(!coordinator.queueSessionRecordIDs.contains(id))
        #expect(coordinator.queuePausedRecordID == nil)
        #expect(coordinator.transferJournal.records.contains { $0.id == id })
        await finishLiveRun(fixture, coordinator, live)
    }

    @Test func removingANonPausedCardThrowsNamedReason() async throws {
        let (fixture, coordinator, id, live) = try await makeCoordinatorWithPausedRunningCard()
        #expect(throws: FileOperationError.self) { try coordinator.removePausedCardFromQueue(UUID()) }
        #expect(coordinator.queuePausedRecordID == id)
        await finishLiveRun(fixture, coordinator, live)
    }

    @Test func startingOneCardAddsItsRunningRowToTheTransferList() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let live = Task { await coordinator.startOperation() }
        #expect(await waitUntil { await fixture.operations.starts.count == 1 })

        let row = try #require(coordinator.queuePresentation.rows.first)
        #expect(coordinator.queuePresentation.rows.count == 1)
        #expect(row.cardName == fixture.folders.source.lastPathComponent)
        #expect(row.isRunning)

        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        await live.value
    }

    @Test func setupStartStagesTheFinalCardAndRunsSeparateTransfers() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false

        _ = try await coordinator.enqueueSelectionPrepared()
        #expect(!coordinator.queueSessionStarted)
        let firstID = try #require(coordinator.stagedSetupTransfers.first?.id)
        let secondCard = fixture.folders.root.appendingPathComponent("second-card", isDirectory: true)
        try FileManager.default.createDirectory(at: secondCard, withIntermediateDirectories: true)
        try Data("second card".utf8).write(to: secondCard.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = secondCard
        try #require(await waitUntil(timeout: .seconds(15)) {
            coordinator.sourceFolderInfo?.url == secondCard && !coordinator.isAnalysingSource
        })

        _ = try await coordinator.startSetupTransfersPrepared()

        #expect(coordinator.transferJournal.records.count == 2)
        let finalID = try #require(coordinator.transferJournal.records.first { $0.id != firstID }?.id)
        #expect(coordinator.queuePresentation.rows.map(\.id) == [firstID, finalID])
        #expect(Set(coordinator.transferJournal.records.map { $0.source.url.resolvingSymlinksInPath() }) ==
            Set([fixture.folders.source.resolvingSymlinksInPath(), secondCard.resolvingSymlinksInPath()]))
        #expect(coordinator.sourceURL == nil)
        #expect(coordinator.queueIsRunning)
        #expect(coordinator.queueSessionStarted)
        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        #expect(await waitUntil { !coordinator.isOperationInProgress })
    }

    @Test func setupStartReturnsTheComposerRecordID() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false

        let committedMaybe = try await coordinator.startSetupTransfersPrepared()
        let committedID = try #require(committedMaybe)

        #expect(coordinator.queuePresentation.rows.contains { $0.id == committedID })
        #expect(coordinator.sourceURL == nil)
        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        #expect(await waitUntil { !coordinator.isOperationInProgress })
    }

    @Test func setupStartReturnsNilWhenStartingOnlyStagedCards() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let stagedID = try await coordinator.enqueueSelectionPrepared()

        let committedID = try await coordinator.startSetupTransfersPrepared()

        #expect(committedID == nil)
        #expect(coordinator.queuePresentation.rows.contains { $0.id == stagedID })
        #expect(coordinator.queueIsRunning)
        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        #expect(await waitUntil { !coordinator.isOperationInProgress })
    }

    @Test func setupStartRejectsAnEmptyBatch() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.sourceURL = nil

        do {
            _ = try await coordinator.startSetupTransfersPrepared()
            Issue.record("Expected an empty setup batch to be rejected")
        } catch let error as FileOperationError {
            guard case .unsafeOperation(let message) = error else {
                Issue.record("Expected unsafeOperation, got \(error)")
                return
            }
            #expect(message == "Choose a card and backups first.")
        }
    }

    /// Editing a queued card keeps the Finder-file choice it was queued with,
    /// even after Settings changed; the edit's end returns to Settings.
    @Test func editingAQueuedTransferKeepsItsFinderFileChoice() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generalSettings.skipFinderViewFiles = false
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        #expect(coordinator.stagedSetupTransfers.first?.cameraSettings.skipFinderViewFiles == false)
        coordinator.generalSettings.skipFinderViewFiles = true

        try await coordinator.editSetupTransferPrepared(id: id)
        #expect(!coordinator.cameraLabelSettings.skipFinderViewFiles)
        coordinator.cancelSetupTransferEdit()
        #expect(coordinator.cameraLabelSettings.skipFinderViewFiles)

        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.reportSettings.notes = "Edited"
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        _ = try await coordinator.enqueueSelectionPrepared()
        let updated = try #require(coordinator.stagedSetupTransfers.first { $0.id == id })
        #expect(updated.reportSettings.notes == "Edited")
        #expect(!updated.cameraSettings.skipFinderViewFiles)
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.cameraLabelSettings.skipFinderViewFiles)
    }

    @Test(arguments: [true, false])
    func leavingQueuedEditUsesCurrentFinderSetting(project: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generalSettings.skipFinderViewFiles = false
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        coordinator.generalSettings.skipFinderViewFiles = true
        try await coordinator.editSetupTransferPrepared(id: id)
        if project {
            coordinator.usesProjectWorkflow = true
            // Leaving the edit empties Setup again.
            coordinator.sourceURL = fixture.folders.source
        } else {
            let newSource = fixture.folders.root.appendingPathComponent("another-card", isDirectory: true)
            try FileManager.default.createDirectory(at: newSource, withIntermediateDirectories: true)
            try Data("another".utf8).write(to: newSource.appendingPathComponent("clip.mov"))
            coordinator.sourceURL = newSource
        }
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.cameraLabelSettings.skipFinderViewFiles)
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        await coordinator.startOperation()
        let start = try #require(await fixture.operations.starts.first)
        #expect(start.skipFinderViewFiles)
    }

    @Test func directRunDuringQueuedEditUsesCurrentFinderSetting() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generalSettings.skipFinderViewFiles = false
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        coordinator.generalSettings.skipFinderViewFiles = true
        try await coordinator.editSetupTransferPrepared(id: id)
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        await coordinator.startOperation()
        let start = try #require(await fixture.operations.starts.first)
        #expect(start.skipFinderViewFiles)
    }

    /// A queued card runs with the choice saved in its own record. A card
    /// added from Setup meanwhile gets the choice in Settings, and one added in
    /// the queue gets the queue's choice.
    /// Plant: in `cameraLabelSettings`, use the choice in Settings only when
    /// `isReplayingQueuedTransfer` is false.
    @Test(arguments: [true, false])
    func aCardAddedDuringAQueuedRunUsesTheFinderSetting(fromSetup: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generalSettings.skipFinderViewFiles = false
        let next = fixture.folders.root.appendingPathComponent("next-card", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try Data("next".utf8).write(to: next.appendingPathComponent("B.ARW"))

        _ = try await coordinator.startSetupTransfersPrepared()
        #expect(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        #expect(coordinator.isReplayingQueuedTransfer)
        if fromSetup {
            coordinator.sourceURL = next
            #expect(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            try await coordinator.enqueueInlineCardPrepared(
                source: next, destinations: [fixture.folders.primary],
                verificationMode: .standard, generateASCMHL: false
            )
        }
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        coordinator.cancelOperation()
        await fixture.cleanup()

        #expect(added?.source.url.lastPathComponent == "next-card")
        #expect(added?.cameraSettings.skipFinderViewFiles == false)
    }

    @Test(arguments: [false, true])
    func saveWaitsForRefreshedReadinessOnlyForTheSameSelection(changeSelection: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let worker = coordinator.selectionWorker
        let gate = DriveWorkerGate()
        let mount = DriveAccessWorker.mountKey(for: fixture.folders.source)
        let blocker = Task {
            try await worker.perform(mountKey: mount, jobKey: "test.holdReadiness") { gate.wait() }
        }
        defer { gate.release() }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })

        // Hold the filesystem check, then publish a second folder update
        // while the Save action is waiting for the first one.
        coordinator.folderInfoService.objectWillChange.send()
        let save = Task { try await coordinator.enqueueSelectionPrepared() }
        try #require(await waitUntil(timeout: .seconds(10)) {
            coordinator.isCommittingSelection && worker.queuedCount > 0
        })
        if changeSelection {
            coordinator.destinationURLs = [fixture.folders.secondary]
        } else {
            coordinator.folderInfoService.objectWillChange.send()
        }
        gate.release()
        try await blocker.value
        if changeSelection {
            await #expect(throws: (any Error).self) { try await save.value }
            #expect(coordinator.transferJournal.records.isEmpty)
        } else {
            let id = try await save.value
            #expect(coordinator.stagedSetupTransfers.map(\.id) == [id])
        }
    }

    @Test func editCancelRestoresComposerAndUpdateReplacesSnapshotInPlace() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .standard
        coordinator.cameraLabelSettings.label = "Original label"
        coordinator.reportSettings.operatorName = "Alex"
        coordinator.reportSettings.notes = "Keep original notes"
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        let originalDestinations = coordinator.destinationURLs
        let secondSource = fixture.folders.root.appendingPathComponent("second-card", isDirectory: true)
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
        try Data("second".utf8).write(to: secondSource.appendingPathComponent("C.ARW"))
        coordinator.sourceURL = secondSource
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        _ = try await coordinator.enqueueSelectionPrepared()
        let originalOrder = coordinator.stagedSetupTransfers.map(\.id)

        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.destinationURLs = [fixture.folders.primary]
        coordinator.verificationMode = .paranoid
        coordinator.reportSettings.notes = "Discarded edit"
        coordinator.cancelSetupTransferEdit()
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.sourceURL == nil)
        #expect(coordinator.destinationURLs == originalDestinations)
        #expect(coordinator.verificationMode == .standard)
        #expect(coordinator.reportSettings.notes == "Keep original notes")

        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.destinationURLs = [fixture.folders.secondary]
        coordinator.verificationMode = .thorough
        coordinator.generateASCMHL = false
        coordinator.cameraLabelSettings.label = "Camera C"
        coordinator.reportSettings.makeReport = false
        #expect(await waitUntil { !coordinator.isAnalysingSource })

        _ = try await coordinator.enqueueSelectionPrepared()

        #expect(coordinator.stagedSetupTransfers.count == 2)
        #expect(coordinator.stagedSetupTransfers.map(\.id) == originalOrder)
        let updated = try #require(coordinator.stagedSetupTransfers.first { $0.id == id })
        #expect(updated.id == id)
        #expect(updated.source.url.resolvingSymlinksInPath() == fixture.folders.source.resolvingSymlinksInPath())
        #expect(updated.destinations.map(\.url) == [fixture.folders.secondary])
        #expect(updated.verificationMode == .thorough)
        #expect(!updated.generateASCMHL)
        #expect(updated.cameraSettings.label == "Camera C")
        #expect(!updated.reportSettings.makeReport)
        #expect(updated.reportSettings.operatorName == "Alex")
        #expect(updated.reportSettings.notes == "Keep original notes")
        #expect(coordinator.sourceURL == nil)
    }

    @Test(arguments: [true, false])
    func replacedSetupSelectionCannotBeQueued(replaceSource: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let selected = replaceSource ? fixture.folders.source : fixture.folders.primary
        try FileManager.default.moveItem(at: selected, to: fixture.folders.root.appendingPathComponent("original-moved"))
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: selected.appendingPathComponent("replacement.bin"))
        await #expect(throws: (any Error).self) {
            try await fixture.coordinator.enqueueSelectionPrepared()
        }
        #expect(fixture.coordinator.transferJournal.records.isEmpty)
        await fixture.coordinator.startOperation()
        #expect(await fixture.operations.starts.isEmpty)
        #expect(fixture.coordinator.operationState == .failed)
    }

    @Test func editingNeverAdoptsAReplacementAtTheSavedPath() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        let source = fixture.folders.source
        try FileManager.default.moveItem(at: source, to: fixture.folders.root.appendingPathComponent("original-moved"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: source.appendingPathComponent("replacement.mov"))
        do {
            try await coordinator.editSetupTransferPrepared(id: id)
            let loaded = try #require(coordinator.sourceURL)
            #expect(loaded != source)
        } catch {
            #expect(coordinator.editingSetupTransferID == nil)
            #expect(coordinator.sourceURL == nil)
        }
        coordinator.cancelSetupTransferEdit()
    }

    @Test func replacementWhileEditingCannotBeSavedAsTheOriginalSelection() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        try await coordinator.editSetupTransferPrepared(id: id)
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        let original = try #require(coordinator.transferJournal.records.first { $0.id == id })
        try FileManager.default.moveItem(at: fixture.folders.primary, to: fixture.folders.root.appendingPathComponent("old-backup"))
        try FileManager.default.createDirectory(at: fixture.folders.primary, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            try await coordinator.enqueueSelectionPrepared()
        }
        #expect(coordinator.editingSetupTransferID == id)
        #expect(coordinator.transferJournal.records.first { $0.id == id }?.destinations.first?.resourceID == original.destinations.first?.resourceID)
        coordinator.cancelSetupTransferEdit()
    }

    /// Plant: restore the `!isOperationInProgress` guard in
    /// `editSetupTransfer`; the waiting card can no longer use the composer.
    @Test func waitingCardCanBeEditedWhileAnotherRunIsActive() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let waitingID = try #require(coordinator.stagedSetupTransfers.first?.id)

        let runningSource = fixture.folders.root.appendingPathComponent("running-card", isDirectory: true)
        try FileManager.default.createDirectory(at: runningSource, withIntermediateDirectories: true)
        try Data("running".utf8).write(to: runningSource.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = runningSource
        #expect(await waitUntil { !coordinator.isAnalysingSource })
        let run = Task { await coordinator.startOperation() }
        #expect(await waitUntil { await fixture.operations.starts.count == 1 })

        try await coordinator.editSetupTransferPrepared(id: waitingID)

        #expect(coordinator.editingSetupTransferID == waitingID)
        #expect(coordinator.sourceURL?.resolvingSymlinksInPath() == fixture.folders.source.resolvingSymlinksInPath())
        coordinator.cancelOperation()
        await fixture.operations.release()
        _ = await run.value
        fixture.folders.cleanup()
    }

    @Test func formOverridesModeAndMHLThroughTheSamePath() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .quick
        coordinator.generateASCMHL = false
        try coordinator.enqueue(source: fixture.folders.source, destinations: [fixture.folders.primary],
                                verificationMode: .thorough, generateASCMHL: true)
        let record = try #require(coordinator.transferJournal.records.first)
        #expect(record.verificationMode == .thorough)
        #expect(record.generateASCMHL)
        #expect(coordinator.sourceURL == fixture.folders.source)
    }

    @Test func unsafeSelectionDoesNotClearSourceOrPersist() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let source = fixture.folders.source
        let inside = source.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        coordinator.destinationURLs = [inside]
        await #expect(throws: FileOperationError.self) {
            try await coordinator.enqueueSelectionPrepared()
        }
        #expect(coordinator.sourceURL == source)
        #expect(coordinator.destinationURLs == [inside])
        #expect(coordinator.transferJournal.records.isEmpty)
        #expect(throws: FileOperationError.self) {
            try coordinator.enqueue(source: source, destinations: [fixture.folders.primary, fixture.folders.primary])
        }
        #expect(throws: FileOperationError.self) {
            try coordinator.enqueue(source: source, destinations: [URL(fileURLWithPath: "/")])
        }
        // Missing volume facts must still refuse a backup on the source drive.
        let card = URL(fileURLWithPath: "/Volumes/BitMatchQueueTest-\(UUID().uuidString)")
        #expect(throws: FileOperationError.self) {
            try coordinator.enqueue(source: card.appendingPathComponent("DCIM"), destinations: [card])
        }
    }

    @Test func persistenceFailureKeepsSelection() async throws {
        let fixture = try await SharedProjectFixture.make(corruptJournal: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let backups = fixture.coordinator.destinationURLs
        await #expect(throws: (any Error).self) {
            try await fixture.coordinator.enqueueSelectionPrepared()
        }
        #expect(fixture.coordinator.sourceURL == fixture.folders.source)
        #expect(fixture.coordinator.destinationURLs == backups)
        #expect(fixture.coordinator.transferJournal.records.isEmpty)
    }

    @Test func cancellingLiveTransferStopsQueuedNextCard() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.destinationURLs = [fixture.folders.primary]
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let live = Task { await coordinator.startOperation() }
        #expect(await waitUntil { await fixture.operations.starts.count == 1 })
        // Empty sources are refused by design; the next card needs a file to
        // exercise cancellation, not the refusal path.
        try Data("next card".utf8).write(to: fixture.folders.secondary.appendingPathComponent("B.ARW"))
        try coordinator.enqueueNext(source: fixture.folders.secondary)
        coordinator.cancelOperation()
        await live.value
        #expect(!coordinator.queueIsRunning)
        #expect(coordinator.queuedCardCount == 1)
        #expect(await fixture.operations.starts.count == 1)
    }

    @Test func projectSelectionCannotBeQueuedAsOneTime() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        #expect(!fixture.coordinator.canEnqueueSelection)
        await #expect(throws: FileOperationError.self) {
            try await fixture.coordinator.enqueueSelectionPrepared()
        }
        #expect(fixture.coordinator.transferJournal.records.isEmpty)
    }

    @Test func queueNextWaitsForLiveTransferAndUsesItsBackups() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let operations = GatedQueuePipeline()
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        coordinator.sourceURL = folders.source
        coordinator.destinationURLs = [folders.primary]
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = false
        let live = Task { await coordinator.startOperation() }
        defer { Task { await operations.gate.release() } }
        let started = await waitUntil { await operations.gate.starts.count == 1 }
        #expect(started)
        // A changed setup selection must not redirect the next card's backups
        // or change its settings: it gets the running transfer's own.
        coordinator.destinationURLs = [folders.secondary]
        coordinator.verificationMode = .quick
        coordinator.generateASCMHL = true
        try Data("next card".utf8).write(to: folders.secondary.appendingPathComponent("B.ARW"))
        try coordinator.enqueueNext(source: folders.secondary)
        #expect(coordinator.queueIsRunning)
        let queued = coordinator.transferJournal.records.first { $0.state == .queued }
        #expect(queued?.destinations.map(\.url) == [folders.primary])
        #expect(queued?.verificationMode == .standard)
        #expect(queued?.generateASCMHL == false)
        for _ in 0..<10 { await Task.yield() }
        #expect(await operations.gate.starts.count == 1)
        await operations.gate.release()
        await live.value
        let finished = await waitUntil(timeout: .seconds(15)) {
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        if !finished { coordinator.cancelOperation() }
        #expect(finished)
        #expect(await operations.gate.starts.count == 2)
        let records = coordinator.transferJournal.records.sorted { $0.createdAt < $1.createdAt }
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.state == .completed })
        if records.count == 2 {
            let ended = try #require(records[0].endedAt)
            let started = try #require(records[1].startedAt)
            #expect(ended <= started)
        }
    }
}

private final class GatedQueuePipeline: FileOperationsService, @unchecked Sendable {
    let gate = RecordingOperationsGate(blocked: true)
    private let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)

    func performFileOperation(
        sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
        settings: CameraLabelSettings, estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        await gate.record(RecordedStart(source: sourceURL, destinations: destinationURLs, label: settings.label,
                                       destinationPathComponents: settings.destinationPathComponents, mode: verificationMode,
                                       skipFinderViewFiles: settings.skipFinderViewFiles))
        return try await pipeline.performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs, verificationMode: verificationMode,
            settings: settings, estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, onFileResult: onFileResult
        )
    }

    func cancelOperation() { pipeline.cancelOperation() }
    func pauseOperation() async { await pipeline.pauseOperation() }
    func resumeOperation() async { await pipeline.resumeOperation() }
}
