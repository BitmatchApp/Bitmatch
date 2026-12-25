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
    /// The switch for Finder view files is off too: the queued card keeps its
    /// own choice, so a change there would not reach it.
    /// Plant: in `settingsLockState`, let `isEditingQueuedCard` always be
    /// false, or in `.hiddenFiles` leave out the edit.
    @Test(arguments: [true, false])
    func settingsThatAnEditPutsBackAreOffUntilItEnds(saved: Bool) async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        #expect(coordinator.settingsLock(.folderName) == nil)

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        for control in [SettingsControl.hiddenFiles, .folderName, .clipPictures, .pluggedInCard] {
            #expect(coordinator.settingsLock(control) == "Finish editing the queued card to change this.")
        }
        #expect(coordinator.settingsLock(.clearJobDetails) == "Finish editing the queued card to clear these.")

        if saved {
            _ = try await coordinator.enqueueSelectionPrepared()
        } else {
            coordinator.cancelSetupTransferEdit()
        }
        #expect(coordinator.editingSetupTransferID == nil)
        #expect(coordinator.settingsLock(.folderName) == nil)
    }

    /// Speed is one setting for every card. It may hide the choices about
    /// checking only when Quick is all there is.
    /// Plant: in `speedMode`, return `verificationMode`, or leave out the
    /// waiting cards or the choice an edit puts back.
    @Test func speedGoesByEveryCardStillToCome() async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        // A Standard card waits while Setup says Quick.
        coordinator.verificationMode = .quick
        #expect(coordinator.speedMode == .standard)

        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.verificationMode = .quick
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
        _ = try await coordinator.enqueueSelectionPrepared()
        #expect(coordinator.speedMode == .quick)

        // Editing the Quick card must not hide what the usual mode needs.
        coordinator.verificationMode = .thorough
        try await coordinator.editSetupTransferPrepared(id: id)
        #expect(coordinator.verificationMode == .quick)
        #expect(coordinator.speedMode == .thorough)
        coordinator.cancelSetupTransferEdit()
        #expect(coordinator.speedMode == .thorough)
    }

    /// The whole reports page in Settings is the queued card's during an edit:
    /// "Create reports", the name and the job details. One line above it says
    /// so. Afterwards the earlier values are back, so the text below the job
    /// details may not say that they are used for new copies.
    /// Plant: let `reportsEditNote` or `jobDetailsNote` ignore the edit.
    @Test func settingsSaysWhoseReportChoicesItShows() async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let usual = "Used for new copies and Master Reports until you clear it. Cards already in the queue keep theirs."
        #expect(coordinator.jobDetailsNote == usual)
        #expect(coordinator.reportsEditNote == nil)

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        #expect(coordinator.reportSettings.notes == "For the queued card")
        #expect(coordinator.reportsEditNote == "These choices are for the queued card you are editing.")
        #expect(coordinator.jobDetailsNote == nil)

        _ = try await coordinator.enqueueSelectionPrepared()
        #expect(coordinator.reportSettings.notes == "For the chosen card")
        #expect(coordinator.jobDetailsNote == usual)
        #expect(coordinator.reportsEditNote == nil)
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
        coordinator.reportSettings.enableAutoCameraDetection = false
        coordinator.reportSettings.autoPopulateSource = false
        coordinator.reportSettings.showCameraDetectionNotifications = false
        coordinator.reportSettings.includeThumbnails = true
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
        // These switches are about the app, not about one card.
        for reports in [coordinator.reportSettings, ReportPrefsStore(defaults: fixture.folders.defaults).load()] {
            #expect(!reports.enableAutoCameraDetection)
            #expect(!reports.autoPopulateSource)
            #expect(!reports.showCameraDetectionNotifications)
            #expect(reports.includeThumbnails)
        }
    }

    enum EditEnd: CaseIterable { case cardGone, projectChosen, oldResultOpened }

    /// No other card takes over the waiting card's values, so the person's own
    /// come back.
    /// Plants: in `endSetupTransferEdit`, delete the `sourceURL != nil` check;
    /// in `usesProjectWorkflow`, call `endSetupTransferEdit()`; in
    /// `reviewQueuedTransfer`, delete `cancelSetupTransferEdit()`.
    @Test(arguments: EditEnd.allCases)
    func anEditThatEndsWithoutAnotherCardLeavesTheUsualChoices(end: EditEnd) async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.generateASCMHL = false
        coordinator.cameraLabelSettings.label = "B Cam"
        let history = coordinator.transferJournal
        let old = try history.enqueue(
            sourceURL: fixture.folders.source, destinationURLs: [fixture.folders.primary], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try history.fail(id: old, summary: "Reader stopped", reason: .sourceReadFailed)
        let before = SavedChoices(fixture.folders.defaults)
        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)

        switch end {
        case .cardGone: coordinator.sourceURL = nil
        case .projectChosen: coordinator.usesProjectWorkflow = true
        case .oldResultOpened:
            coordinator.reviewQueuedTransfer(old)
            #expect(coordinator.verificationMode == .standard)
            #expect(SavedChoices(fixture.folders.defaults) == before)
            // A new transfer starts without a card, and so without a label.
            coordinator.startNewTransfer()
            coordinator.cameraLabelSettings.label = "B Cam"
        }

        #expect(coordinator.editingSetupTransferID == nil)
        // A project keeps the card and backups that Setup shows.
        #expect(coordinator.destinationURLs == [end == .projectChosen ? fixture.folders.secondary : fixture.folders.primary])
        #expect(coordinator.verificationMode == .thorough)
        #expect(!coordinator.generateASCMHL)
        #expect(coordinator.reportSettings.notes == "For the chosen card")
        #expect(SavedChoices(fixture.folders.defaults) == before)
        // The waiting card still has its own.
        #expect(coordinator.stagedSetupTransfers.first?.verificationMode == .standard)
    }

    /// The backups chosen while a card copies are for the next card, so they
    /// are the last used ones. A waiting card's are not.
    /// Plants: in `MacVolumeAccessModel.observeSelection`, ask
    /// `isReplayingQueuedTransfer` again; ask nothing.
    @Test func lastUsedBackupsAreTheOnesThePersonChose() async throws {
        let (fixture, id, _) = try await fixtureWithChosenCard(blocked: true)
        let coordinator = fixture.coordinator
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        volumes.saveLastDestinations([fixture.folders.primary])
        func lastUsed() -> [String]? { fixture.folders.defaults.stringArray(forKey: "lastUsedDestinations") }

        try await beginEdit(coordinator, id: id, backup: fixture.folders.secondary)
        #expect(lastUsed() == [fixture.folders.primary.path])
        coordinator.cancelSetupTransferEdit()
        #expect(lastUsed() == [fixture.folders.primary.path])

        coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        coordinator.destinationURLs = [fixture.folders.secondary]
        #expect(lastUsed() == [fixture.folders.secondary.path])
        coordinator.cancelOperation()
        await fixture.cleanup()
    }
}
