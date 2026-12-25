import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Saving an edit to a queued card must not lose the card already chosen in
/// Setup but not added yet.
@MainActor
@Suite(.serialized)
struct QueuedEditComposerTests {
    /// Queues the fixture's card, then chooses a second card without adding it.
    private func fixtureWithChosenCard(
        blocked: Bool = false
    ) async throws -> (fixture: SharedProjectFixture, queuedID: UUID, chosen: URL) {
        let fixture = try await SharedProjectFixture.make(blocked: blocked, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .standard
        let queuedID = try await coordinator.enqueueSelectionPrepared()
        let chosen = fixture.folders.root.appendingPathComponent("chosen-card", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try Data("chosen".utf8).write(to: chosen.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = chosen
        coordinator.destinationURLs = [fixture.folders.primary]
        coordinator.verificationMode = .thorough
        coordinator.reportSettings.notes = "For the chosen card"
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
        return (fixture, queuedID, chosen)
    }

    private func beginEdit(_ coordinator: SharedAppCoordinator, id: UUID, backup: URL) async throws {
        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.destinationURLs = [backup]
        coordinator.verificationMode = .paranoid
        coordinator.reportSettings.notes = "For the queued card"
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
    }

    private func expectChosenCard(_ coordinator: SharedAppCoordinator, _ chosen: URL, backup: URL) {
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.sourceURL == chosen)
        #expect(coordinator.destinationURLs == [backup])
        #expect(coordinator.verificationMode == .thorough)
        #expect(coordinator.reportSettings.notes == "For the chosen card")
    }

    @Test(arguments: [true, false])
    func updateBringsBackTheChosenCard(prepared: Bool) async throws {
        let (fixture, id, chosen) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)

        if prepared {
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            _ = try coordinator.enqueueSelection()
        }

        expectChosenCard(coordinator, chosen, backup: fixture.folders.primary)
        let updated = try #require(coordinator.stagedSetupTransfers.first)
        #expect(updated.id == id)
        #expect(updated.verificationMode == .paranoid)
        #expect(updated.destinations.map(\.url.lastPathComponent) == ["secondary"])
        // The chosen card was never added, so Update must not queue it.
        #expect(coordinator.transferJournal.records.count == 1)
        #expect(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
    }

    /// Cards can share a path. Choosing the same path again during an edit
    /// takes the card that is there now, so the row is another card, and the
    /// failed card needs its own row again. Without it the queue could say
    /// that every card is safe. (Another path ends the edit instead.)
    /// Plant: in `putBackAttemptAfterEdit`, return at once.
    @Test(arguments: [true, false])
    func editingARetryToAnotherCardPutsTheFailedCardBack(prepared: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let failed = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        try journal.fail(id: failed, summary: "Card failed")
        let retry = try journal.requeue(id: failed)
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [retry], skippedRecordIDs: [], pausedRecordID: nil, ended: false, started: true))
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())

        try await coordinator.editSetupTransferPrepared(id: retry)
        let edited = try #require(coordinator.sourceURL)
        // The first card stays on disk, so its file number is not used again.
        try FileManager.default.moveItem(
            at: folders.source, to: folders.root.appendingPathComponent("first-card", isDirectory: true))
        try FileManager.default.createDirectory(at: folders.source, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: folders.source.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = edited
        #expect(coordinator.editingSetupTransferID == retry)
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
        guard prepared else {
            // The way without preparation takes no other card at the same path.
            #expect(throws: LocalTransferJournalError.self) { try coordinator.enqueueSelection() }
            #expect(journal.records.count == 2)
            #expect(journal.records.first { $0.id == retry }?.retryOf == failed)
            #expect(coordinator.editingSetupTransferID == retry)
            return
        }
        _ = try await coordinator.enqueueSelectionPrepared()

        #expect(journal.records.count == 2)
        let changed = try #require(journal.records.first { $0.id == retry })
        #expect(changed.retryOf == nil)
        #expect(coordinator.queueSessionRecordOrder == [failed, retry])
        #expect(coordinator.queuePresentation.rows.first?.safetyState == .failed)
        #expect(journal.loadQueueSession()?.recordIDs == [failed, retry])
        #expect(coordinator.queueRunCommandEnabled)
    }

    /// An edit stops the read of the chosen card's camera. The card gets its
    /// name after the edit, whether it was saved or cancelled.
    /// Plant: in `cancelSetupTransferEdit`, do not start the read again.
    @Test(arguments: [true, false])
    func theChosenCardStillGetsItsCameraName(saved: Bool) async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let card = fixture.folders.root.appendingPathComponent("wedding", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: card.appendingPathComponent("ACAM_0001.mov"))
        // No suspension between these two lines, so the read cannot finish.
        coordinator.sourceURL = card
        try coordinator.editSetupTransfer(id)
        #expect(coordinator.cameraLabelSettings.label.isEmpty)

        if saved {
            try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            coordinator.cancelSetupTransferEdit()
        }

        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.sourceURL == card)
        #expect(await waitUntil(timeout: .seconds(10)) { coordinator.cameraLabelSettings.label == "wedding A-Cam" })
        // The name belongs to the chosen card, not to the one that was edited.
        #expect(coordinator.stagedSetupTransfers.first?.cameraSettings.label.isEmpty == true)
    }

    /// Settings shows some of the values that Setup holds. An edit fills them
    /// with the queued card's values and then puts the earlier ones back, so a
    /// change made there meanwhile would be lost. Those controls are off.
    /// Plant: let `settingsLockReason` always be nil.
    @Test(arguments: [true, false])
    func settingsThatAnEditPutsBackAreOffUntilItEnds(saved: Bool) async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        #expect(coordinator.settingsLockReason == nil)

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        #expect(coordinator.settingsLockReason == "Finish editing the queued card to change this.")

        if saved {
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            coordinator.cancelSetupTransferEdit()
        }
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.settingsLockReason == nil)
    }

    /// The project details in Settings are the queued card's during an edit.
    /// Afterwards the earlier ones are back, so the text beside them may not
    /// say that they stay on every report.
    /// Plant: let `projectDetailsNote` ignore the edit.
    @Test func settingsSaysWhoseProjectDetailsItShows() async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let usual = "These details appear on every report until you clear them."
        #expect(coordinator.projectDetailsNote == usual)

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        #expect(coordinator.reportSettings.notes == "For the queued card")
        #expect(coordinator.projectDetailsNote == "These details are for the queued card you are editing.")

        _ = try await coordinator.enqueueSelectionPrepared()
        #expect(coordinator.reportSettings.notes == "For the chosen card")
        #expect(coordinator.projectDetailsNote == usual)
    }

    @Test func startDuringAnEditLeavesTheChosenCardInSetup() async throws {
        let (fixture, id, chosen) = try await fixtureWithChosenCard(blocked: true)
        let coordinator = fixture.coordinator
        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)

        _ = try await coordinator.startSetupTransfersPrepared()

        #expect(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        #expect(await fixture.operations.starts.first?.source.lastPathComponent == "card")
        expectChosenCard(coordinator, chosen, backup: fixture.folders.primary)
        #expect(coordinator.transferJournal.records.map(\.id) == [id])
        coordinator.cancelOperation()
        await fixture.cleanup()
    }

    /// Plant: in `usesProjectWorkflow`, call `endSetupTransferEdit()`.
    @Test func switchingToProjectAndBackEndsTheEditLikeCancel() async throws {
        let (fixture, id, chosen) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)

        coordinator.usesProjectWorkflow = true
        coordinator.usesProjectWorkflow = false

        expectChosenCard(coordinator, chosen, backup: fixture.folders.primary)
        #expect(coordinator.stagedSetupTransfers.map(\.id) == [id])
        #expect(coordinator.stagedSetupTransfers.first?.verificationMode == .standard)
    }

    /// Plant: in `enqueueSelectionPrepared` or `enqueueSelection`, drop
    /// `refuseWaitingCard`.
    @Test(arguments: [true, false])
    func aWaitingCardCannotBeAddedAgain(prepared: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let id = try await coordinator.enqueueSelectionPrepared()
        coordinator.sourceURL = fixture.folders.source
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })

        await #expect(throws: TransferSelectionPreparation.CardAlreadyInQueue.self) {
            if prepared {
                _ = try await coordinator.enqueueSelectionPrepared()
            } else {
                _ = try coordinator.enqueueSelection()
            }
        }
        #expect(coordinator.transferJournal.records.map(\.id) == [id])
    }

    /// Automatic adding and Setup can read the same card at the same moment.
    /// Plant: in `refuseWaitingCard`, ignore `adding`.
    @Test func aCardBeingAddedCannotBeAddedFromSetupToo() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        _ = try await coordinator.startSetupTransfersPrepared()
        try #require(await waitUntil(timeout: .seconds(20)) { await fixture.operations.starts.count == 1 })
        let next = fixture.folders.root.appendingPathComponent("next-card", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try Data("next".utf8).write(to: next.appendingPathComponent("B.ARW"))
        coordinator.sourceURL = next
        try #require(await waitUntil(timeout: .seconds(20)) { coordinator.transferReadiness.isReady })
        let worker = coordinator.selectionWorker
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let holdsCard = Task {
            try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: next), jobKey: "test.hold") { gate.wait() }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })

        let automatic = Task { try await coordinator.enqueueAutomaticallyDetectedCardPrepared(source: next) }
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.cardsBeingAdded.count == 1 })
        let fromSetup = Task { try await coordinator.enqueueSelectionPrepared() }
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.cardsBeingAdded.count == 2 })
        gate.release()
        try await holdsCard.value
        try await automatic.value
        await #expect(throws: TransferSelectionPreparation.CardAlreadyInQueue.self) { _ = try await fromSetup.value }

        #expect(coordinator.stagedSetupTransfers.map(\.source.url.lastPathComponent) == ["next-card"])
        #expect(coordinator.cardsBeingAdded.isEmpty)
        coordinator.cancelOperation()
        await fixture.cleanup()
    }
}
