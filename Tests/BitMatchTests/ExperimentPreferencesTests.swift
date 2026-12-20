#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
struct ExperimentPreferencesTests {
    private func isolated(_ body: (UserDefaults) -> Void) {
        let name = "BitMatch.OptInTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test func freshSetupSkipsInvitationAndHasNoOptIns() {
        isolated { defaults in
            let first = ExperimentPreferences(defaults: defaults)
            #expect(first.enabled.isEmpty)
            #expect(!first.offerAtLaunch(returning: false, idle: true))
            let next = ExperimentPreferences(defaults: defaults)
            #expect(!next.offerAtLaunch(returning: true, idle: true))
            #expect(next.enabled.isEmpty)
        }
    }

    @Test func busyOrInterruptedLaunchDefersUntilAnotherLaunch() {
        isolated { defaults in
            let busy = ExperimentPreferences(defaults: defaults)
            #expect(!busy.offerAtLaunch(returning: false, idle: false))
            #expect(!busy.offerAtLaunch(returning: true, idle: true))
            let interrupted = ExperimentPreferences(defaults: defaults)
            #expect(interrupted.offerAtLaunch(returning: true, idle: true))
            #expect(!interrupted.offerAtLaunch(returning: true, idle: true))
            let next = ExperimentPreferences(defaults: defaults)
            #expect(next.offerAtLaunch(returning: true, idle: true))
            next.markSeen()
            let afterDismissal = ExperimentPreferences(defaults: defaults)
            #expect(!afterDismissal.offerAtLaunch(returning: true, idle: true))
            #expect(afterDismissal.enabled.isEmpty)
        }
    }

    @Test func realJournalWorkTakesPrecedenceOverTheInvitation() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let history = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: history, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        #expect(coordinator.canOfferExperiments)
        coordinator.demoQueueAutoOpen = true
        #expect(!coordinator.canOfferExperiments)
        coordinator.demoQueueAutoOpen = false
        let id = try history.enqueue(sourceURL: folders.source, destinationURLs: [folders.primary],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        #expect(!coordinator.canOfferExperiments)
        try history.markRunning(id: id)
        #expect(!coordinator.canOfferExperiments)
        try history.interrupt(id: id, summary: "Simulated interruption")
        #expect(!coordinator.canOfferExperiments)
        let reopened = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        #expect(!reopened.canOfferExperiments)
    }

    @Test func suspendedChoicesNeverApplyWithoutConsent() {
        isolated { defaults in
            let store = ExperimentPreferences(defaults: defaults)
            store.suspend([.returningCards], startingFrom: [])
            #expect(store.enabled.isEmpty)
            #expect(ExperimentPreferences(defaults: defaults).suspendedChoices == nil)
            store.save([.classicMHL], startingFrom: [])
            #expect(store.suspendedChoices == [.classicMHL, .returningCards])
            store.discardSuspendedChoices()
            #expect(store.suspendedChoices == nil)
            #expect(store.enabled == [.classicMHL])
        }
    }

    @Test func saveMergesOnlyEditedSwitchesAndPersistsDisable() {
        isolated { defaults in
            defaults.set(["unknown", "cascadeLab"], forKey: ExperimentPreferences.choicesKey)
            let store = ExperimentPreferences(defaults: defaults)
            #expect(store.enabled.isEmpty)
            store.save([.returningCards], startingFrom: [])
            store.save([.classicMHL], startingFrom: [])
            #expect(store.enabled == [.returningCards, .classicMHL])
            let draft = ExperimentPreferences.merging([], startingFrom: [.classicMHL], onto: store.enabled)
            #expect(draft == [.returningCards])
            store.save(draft, startingFrom: store.enabled)
            let reopened = ExperimentPreferences(defaults: defaults)
            #expect(reopened.enabled == [.returningCards])
            reopened.save([], startingFrom: reopened.enabled)
            #expect(ExperimentPreferences(defaults: defaults).enabled.isEmpty)
        }
    }
}
#endif
