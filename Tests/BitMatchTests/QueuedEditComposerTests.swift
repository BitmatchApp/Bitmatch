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

    private struct SavedChoices: Equatable {
        let mode: String?
        let ascMHL: Bool?
        let notes: String
        let separator: CameraLabelSettings.Separator
        let label: String
        let leavesOutCompanions: Bool?

        @MainActor init(_ defaults: UserDefaults) {
            mode = defaults.string(forKey: "lastVerificationMode")
            ascMHL = defaults.object(forKey: "BitMatchGenerateASCMHL") as? Bool
            notes = ReportPrefsStore(defaults: defaults).load().notes
            let naming = CameraLabelModel(defaults: defaults).settings
            separator = naming.separator
            label = naming.label
            leavesOutCompanions = defaults.object(forKey: "BitMatchExcludeAppleDouble") as? Bool
        }
    }

    /// An edit shows the waiting card's values. They are not the person's own
    /// choices, so none of them is saved, during the edit or after it.
    /// Plant: in `savesChoices`, drop `&& editingSetupTransferID == nil`.
    @Test(arguments: [true, false])
    func editingAWaitingCardChangesNoSavedChoice(saved: Bool) async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generateASCMHL = false
        coordinator.appleDoubleSelection.enabled = false
        coordinator.cameraLabelSettings.separator = .dash
        coordinator.cameraLabelSettings.label = "B Cam"
        let before = SavedChoices(fixture.folders.defaults)
        try #require(before.mode == VerificationMode.thorough.rawValue)
        try #require(before.notes == "For the chosen card")
        try #require(before.ascMHL == false && before.leavesOutCompanions == false)

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        try #require(coordinator.generateASCMHL && coordinator.cameraLabelSettings.separator != .dash)
        #expect(SavedChoices(fixture.folders.defaults) == before)

        if saved {
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            coordinator.cancelSetupTransferEdit()
        }
        #expect(SavedChoices(fixture.folders.defaults) == before)
        #expect(!coordinator.generateASCMHL)
        #expect(coordinator.cameraLabelSettings.separator == .dash)

        // The edit is over, so the next change is the person's own again.
        coordinator.verificationMode = .standard
        coordinator.cameraLabelSettings.label = "C Cam"
        #expect(SavedChoices(fixture.folders.defaults).mode == VerificationMode.standard.rawValue)
        #expect(SavedChoices(fixture.folders.defaults).label == "C Cam")
    }

    /// Choosing another card ends the edit and leaves its values in Setup.
    /// The next card uses them, so they are the person's choices now.
    /// Plant: in `endSetupTransferEdit`, do not call `saveShownChoices()`.
    @Test func anEditEndedByAnotherCardSavesWhatItShows() async throws {
        let (fixture, id, chosen) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generateASCMHL = false
        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)

        coordinator.sourceURL = chosen

        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.verificationMode == .paranoid)
        #expect(coordinator.generateASCMHL)
        #expect(coordinator.reportSettings.notes == "For the queued card")
        let saved = SavedChoices(fixture.folders.defaults)
        #expect(saved.mode == VerificationMode.paranoid.rawValue)
        #expect(saved.ascMHL == true)
        #expect(saved.notes == "For the queued card")
    }
}
