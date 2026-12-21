#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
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

    @Test func upgradeOffersNewEditionWithoutChangingOldChoices() {
        isolated { defaults in
            let oldKey = String(ExperimentPreferences.choicesKey.dropLast(".choices.v1".count)) + ".seen.2"
            defaults.set(true, forKey: oldKey)
            defaults.set(["returningCards", "readAhead"], forKey: ExperimentPreferences.choicesKey)
            let upgraded = ExperimentPreferences(defaults: defaults)
            #expect(upgraded.offerAtLaunch(returning: true, idle: true))
            upgraded.markSeen()
            let next = ExperimentPreferences(defaults: defaults)
            #expect(!next.offerAtLaunch(returning: true, idle: true))
            #expect(next.enabled == [.returningCards, .readAhead])
            #expect(defaults.bool(forKey: oldKey))
        }
    }

    @Test func busyLaunchDefersUntilIdleAndInterruptedPresentationCanReturnNextLaunch() {
        isolated { defaults in
            let busy = ExperimentPreferences(defaults: defaults)
            #expect(!busy.offerAtLaunch(returning: false, idle: false))
            #expect(!busy.offerAtLaunch(returning: true, idle: false))
            #expect(busy.offerAtLaunch(returning: true, idle: true))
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
            store.save([.readAhead], startingFrom: [])
            #expect(store.suspendedChoices == [.readAhead, .returningCards])
            store.discardSuspendedChoices()
            #expect(store.suspendedChoices == nil)
            #expect(store.enabled == [.readAhead])
        }
    }

    @Test func speedOptionsAreExclusiveAndSnapshotsStayLocal() throws {
        let name = "BitMatch.SpeedTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["classicMHL", "adaptiveWrites", "readAhead", "returningCards"],
                     forKey: ExperimentPreferences.choicesKey)
        let store = ExperimentPreferences(defaults: defaults)
        #expect(store.enabled == [.returningCards])
        let initial = store.enabled
        store.save(ExperimentPreferences.setting(.adaptiveWrites, to: true, in: initial), startingFrom: initial)
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        func queued(_ mode: VerificationMode, _ destinations: [URL]) throws -> LocalTransferRecord {
            let id = try journal.enqueue(sourceURL: folders.source, destinationURLs: destinations,
                verificationMode: mode, cameraSettings: .init(), reportSettings: .init())
            return try #require(journal.storedRecord(id: id))
        }
        let destinations = [folders.primary, folders.secondary]
        var record = try queued(.standard, destinations)
        var run = CameraLabelSettings()
        run.offloadBuffering = store.buffering(for: record)
        #expect(run.offloadBuffering == .adaptive)
        let stale = ExperimentPreferences.setting(.readAhead, to: true, in: initial)
        store.save(stale, startingFrom: initial)
        #expect(store.enabled == [.readAhead, .returningCards])
        #expect(ExperimentPreferences.setting(.adaptiveWrites, to: true, in: store.enabled) == [.adaptiveWrites, .returningCards])
        let next = ExperimentPreferences(defaults: defaults)
        #expect(next.buffering(for: nil) == .ordinary)
        #expect(next.buffering(for: record) == .readAhead)
        for (option, expected) in [(OffloadExperiment.independent, OffloadBuffering.independent), (.cascade, .cascade)] {
            let before = next.enabled
            next.save(ExperimentPreferences.setting(option, to: true, in: before), startingFrom: before)
            #expect(next.enabled.intersection(OffloadExperiment.speedChoices) == [option])
            #expect(next.buffering(for: record) == expected)
            #expect(try next.buffering(for: queued(.standard, [folders.primary])) == .ordinary)
        }
        let recovery = ExperimentPreferences.setting(.partialRecovery, to: true, in: next.enabled)
        #expect(recovery.intersection(OffloadExperiment.transferChoices) == [.partialRecovery])
        #expect(!ExperimentPreferences.setting(.cascade, to: true, in: recovery).contains(.partialRecovery))
        try journal.markRunning(id: record.id)
        try journal.interrupt(id: record.id, summary: "Simulated interruption")
        let retryID = try journal.requeue(id: record.id)
        let retry = try #require(journal.storedRecord(id: retryID))
        #expect(retry.state == .queued && retry.retryOf == record.id)
        #expect(next.buffering(for: retry) == .ordinary)
        for state in [LocalTransferState.interrupted, .failed, .cancelled, .issues, .running] {
            record.state = state
            #expect(next.buffering(for: record) == .ordinary)
        }
        record.state = .queued
        record.startedAt = Date()
        #expect(next.buffering(for: record) == .ordinary)
        #expect(try next.buffering(for: queued(.standard, [folders.primary])) == .ordinary)
        for mode in [VerificationMode.quick, .thorough, .paranoid] {
            #expect(try next.buffering(for: queued(mode, destinations)) == .ordinary)
        }
        #expect(run.offloadBuffering == .adaptive)
        let restored = try JSONDecoder().decode(CameraLabelSettings.self, from: JSONEncoder().encode(run))
        #expect(restored.offloadBuffering == .ordinary)
    }

    @Test func staleDisableAndInterruptedEditsCannotUndoASecondWindow() {
        isolated { defaults in
            let store = ExperimentPreferences(defaults: defaults)
            store.suspend([.returningCards, .adaptiveWrites], startingFrom: [])
            store.save([.adaptiveWrites], startingFrom: [])
            store.save([], startingFrom: [.adaptiveWrites])
            #expect(store.suspendedChoices == [.returningCards])
            store.save([.returningCards], startingFrom: [])
            store.save([], startingFrom: [.returningCards])
            #expect(store.suspendedChoices == nil)
            store.save([.readAhead], startingFrom: [])
            store.save([], startingFrom: [.adaptiveWrites])
            #expect(store.enabled == [.readAhead])
        }
    }

    @Test func saveMergesOnlyEditedSwitchesAndPersistsDisable() {
        isolated { defaults in
            defaults.set(["unknown", "cascadeLab"], forKey: ExperimentPreferences.choicesKey)
            let store = ExperimentPreferences(defaults: defaults)
            #expect(store.enabled.isEmpty)
            store.save([.returningCards], startingFrom: [])
            store.save([.readAhead], startingFrom: [])
            #expect(store.enabled == [.returningCards, .readAhead])
            let draft = ExperimentPreferences.merging([], startingFrom: [.readAhead], onto: store.enabled)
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
