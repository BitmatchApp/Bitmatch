import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// The Mac's transfer settings on a paired iPad or iPhone.
struct RemoteSettingsPresentationTests {
    private func snapshot(mode: VerificationMode = .standard, checksWhileCopying: Bool = true,
                          leavesOut: Bool? = nil, paths: [String]? = nil,
                          operation: UUID? = nil, queueRuns: Bool = false) -> RemoteSnapshot {
        var snapshot = RemoteSnapshot(
            host: HostID(), hostName: "Cart Mac", session: SessionID(), takenAt: Date(timeIntervalSince1970: 0),
            revisions: ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: 1),
            mode: AppMode.copyAndVerify.rawValue, verificationMode: mode,
            cards: [], backups: [], selectedCardID: nil, selectedBackupIDs: [],
            readinessWording: "", readinessStatus: "ready", queue: [],
            outcome: nil, safetyClaim: nil, appleDoubleReview: nil,
            settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 4,
                                     verifyWhileCopying: checksWhileCopying, queueNewCardsAutomatically: false,
                                     autoEjectWhenSafe: false, reportSettingsJSON: Data("{}".utf8)))
        snapshot.operationID = operation
        var controls = RemoteTransferControlsState(paused: false, runningQueue: queueRuns, pausedCard: nil,
                                                   message: nil, selectedSourceName: nil)
        controls.appleDoubleEnabled = leavesOut
        controls.appleDoublePaths = paths
        snapshot.controls = controls
        return snapshot
    }

    private func shown(_ snapshot: RemoteSnapshot, makesReport: Bool = true) -> RemoteSettingsPresentation {
        RemoteSettingsPresentation(snapshot, makesReport: makesReport)
    }

    /// The device can cost a card its verdict, so it says so like the Mac.
    /// Plant: swap the two lines, or warn without looking at the paths.
    @Test func theCompanionSwitchSaysWhatItCosts() {
        #expect(shown(snapshot(leavesOut: true)).companionFiles == SettingsText.companionFilesOn)
        #expect(shown(snapshot(leavesOut: false)).companionFiles == SettingsText.companionFilesOff)
        #expect(shown(snapshot()).companionFiles == nil)
        #expect(shown(snapshot(leavesOut: true, paths: ["._A.MXF"])).companionFilesWarn)
        #expect(!shown(snapshot(leavesOut: true, paths: [])).companionFilesWarn)
        #expect(!shown(snapshot(leavesOut: true)).companionFilesWarn)
        #expect(!shown(snapshot(leavesOut: false, paths: ["._A.MXF"])).companionFilesWarn)
    }

    /// Plant: always return nil for `ascMHLLock`.
    @Test func quickSaysWhyThereIsNoRecord() {
        #expect(shown(snapshot(mode: .quick)).ascMHLLock == SettingsText.ascMHLInQuick)
        #expect(shown(snapshot(mode: .standard)).ascMHLLock == nil)
    }

    /// Plant: always allow clip pictures, or always show the worker count.
    @Test func aChoiceThatDoesNothingIsOffOrHidden() {
        #expect(shown(snapshot(), makesReport: false).clipPicturesAreLocked)
        #expect(!shown(snapshot(), makesReport: true).clipPicturesAreLocked)
        #expect(!shown(snapshot(checksWhileCopying: false)).showsFilesChecked)
        #expect(shown(snapshot(checksWhileCopying: true)).showsFilesChecked)
        #expect(shown(snapshot(checksWhileCopying: false)).showsCheckWhileCopying)
        #expect(shown(snapshot()).clipPicturesLock == nil)
    }

    /// Plant: leave `isQuick` out of any of the four.
    @Test func quickOffersNoChoiceAboutCheckingFiles() {
        let quick = shown(snapshot(mode: .quick), makesReport: true)
        #expect(quick.clipPicturesAreLocked)
        #expect(quick.clipPicturesLock == SettingsText.clipPicturesInQuick)
        #expect(!quick.showsCheckWhileCopying)
        #expect(!quick.showsFilesChecked)
    }

    /// The speed also counts for the cards that wait on the Mac.
    /// Plant: use `snapshot.verificationMode` for the two speed choices.
    @Test func quickKeepsTheSpeedChoicesWhileACardWaits() {
        var waiting = snapshot(mode: .quick)
        waiting.queue = [RemoteQueueRow(recordID: UUID(), title: "A001", stateLabel: "Waiting", summary: "",
                                        stateRaw: LocalTransferState.queued.rawValue)]
        #expect(shown(waiting).showsCheckWhileCopying)
        #expect(shown(waiting).showsFilesChecked)
        waiting.queue = [RemoteQueueRow(recordID: UUID(), title: "A001", stateLabel: "Done", summary: "",
                                        stateRaw: LocalTransferState.completed.rawValue)]
        #expect(!shown(waiting).showsCheckWhileCopying)
        #expect(!shown(waiting).showsFilesChecked)
    }

    /// Plant: look only at `operationID`.
    @Test func theGroupSaysWhyItIsOff() {
        #expect(shown(snapshot(operation: UUID())).lock == SettingsText.Remote.macIsBusy)
        #expect(shown(snapshot(queueRuns: true)).lock == SettingsText.Remote.macIsBusy)
        #expect(shown(snapshot()).lock == nil)
    }
}
