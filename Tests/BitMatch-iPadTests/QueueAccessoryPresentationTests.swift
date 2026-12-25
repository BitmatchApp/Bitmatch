import Foundation
import Testing
import UIKit
@testable import BitMatch_iPad
import BitMatchEngine

struct QueueAccessoryPresentationTests {
    @MainActor @Test(arguments: [true, false])
    func cartAndTransferRestoreIdleTimerOnlyAfterLastOwner(original: Bool) {
        let cart = UUID(), copy = UUID()
        var disabled = original
        let wake = DisplayWakeRequests(read: { disabled }, write: { disabled = $0 }, isAllowed: { true })
        for (first, second) in [(cart, copy), (copy, cart)] {
            wake.set(true, for: cart)
            wake.set(true, for: copy)
            wake.set(true, for: copy)
            wake.set(false, for: first)
            wake.set(false, for: first)
            #expect(disabled)
            wake.set(false, for: second)
            #expect(disabled == original)
        }
    }

    /// The switch changes while a copy runs, in both directions.
    /// Plant: in `refresh`, ignore `isAllowed`.
    @MainActor @Test(arguments: [true, false])
    func theAwakeSwitchWorksDuringACopy(original: Bool) {
        let copy = UUID()
        var disabled = original, allowed = false
        let wake = DisplayWakeRequests(read: { disabled }, write: { disabled = $0 }, isAllowed: { allowed })
        wake.set(true, for: copy)
        #expect(disabled == original)
        allowed = true
        wake.refresh()
        #expect(disabled)
        allowed = false
        wake.refresh()
        #expect(disabled == original)
        allowed = true
        wake.refresh()
        wake.set(false, for: copy)
        #expect(disabled == original)
        // With nothing running, the switch changes nothing.
        wake.refresh()
        #expect(disabled == original)
    }

    /// The one that the app uses obeys the saved switch. Nothing here waits,
    /// so no other test sees the changed values.
    /// Plant: give `DisplayWakeRequests.shared` `isAllowed: { true }`.
    @MainActor @Test func theAppsOwnRequestsObeyTheSavedSwitch() {
        withTheAwakeSwitch { setSwitch in
            let owner = UUID()
            defer { DisplayWakeRequests.shared.set(false, for: owner) }
            DisplayWakeRequests.shared.set(true, for: owner)
            #expect(!UIApplication.shared.isIdleTimerDisabled)
            setSwitch(true)
            #expect(UIApplication.shared.isIdleTimerDisabled)
        }
    }

    /// The queue holds this one from the first card to the last, so the screen
    /// can't lock while the next card is read.
    /// Plant: on iOS, return nil from `ProcessInfoSleepPreventer.beginActivity`.
    @MainActor @Test func aRunningQueueKeepsTheScreenAwakeBetweenCards() {
        withTheAwakeSwitch { setSwitch in
            setSwitch(true)
            let locksAlone = UIApplication.shared.isIdleTimerDisabled
            let queue = TransferKeepAwake(preventer: ProcessInfoSleepPreventer(), reason: "Queue")
            let copy = UUID()
            DisplayWakeRequests.shared.set(true, for: copy)
            DisplayWakeRequests.shared.set(false, for: copy)
            #expect(UIApplication.shared.isIdleTimerDisabled)
            queue.release()
            #expect(UIApplication.shared.isIdleTimerDisabled == locksAlone)
        }
    }

    /// Starts with the switch off and the screen free to lock, and puts
    /// everything back.
    @MainActor private func withTheAwakeSwitch(_ body: (_ setSwitch: (Bool) -> Void) -> Void) {
        let key = "PreventAutoLockDuringTransfer", app = UIApplication.shared
        let saved = UserDefaults.standard.object(forKey: key)
        func setSwitch(_ on: Bool) {
            UserDefaults.standard.set(on, forKey: key)
            DisplayWakeRequests.shared.refresh()
        }
        setSwitch(false)
        let original = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = false
        body(setSwitch)
        setSwitch(false)
        app.isIdleTimerDisabled = original
        UserDefaults.standard.set(saved, forKey: key)
        if saved == nil { UserDefaults.standard.removeObject(forKey: key) }
        DisplayWakeRequests.shared.refresh()
    }

    /// Plant: leave `isCopying` out of `dimsScreen`.
    @MainActor @Test func onlyACopyThatStaysAwakeIsDimmed() {
        #expect(IOSBackgroundTaskService.dimsScreen(isCopying: true, keepsAwake: true, dims: true))
        #expect(!IOSBackgroundTaskService.dimsScreen(isCopying: false, keepsAwake: true, dims: true))
        #expect(!IOSBackgroundTaskService.dimsScreen(isCopying: true, keepsAwake: false, dims: true))
        #expect(!IOSBackgroundTaskService.dimsScreen(isCopying: true, keepsAwake: true, dims: false))
    }

    @MainActor @Test func presentingTransfersDoesNotReopenAnEmptyQueue() {
        let state = MobileQueueState()
        let active = row("Roll 01", state: .copying(progress: 30), progress: 0.3)
        state.openQueue(rows: [active])
        #expect(state.showingQueue)
        state.update(previousRows: [active], currentRows: [])
        #expect(!state.showingQueue)
        state.openQueue(rows: [])
        #expect(!state.showingQueue)
        state.update(previousRows: [], currentRows: [active])
        #expect(!state.showingQueue)
    }

    @MainActor @Test func queueOpensTallForSeveralCardsAndPreservesTheChosenHeightUntilDismissed() {
        let state = MobileQueueState()
        let active = row("Roll 01", state: .copying(progress: 30), progress: 0.3)
        let next = row("Roll 02", state: .waiting)
        state.openQueue(rows: [active, next])
        #expect(state.detent == .large)
        state.update(previousRows: [active, next], currentRows: [active])
        #expect(state.detent == .large)
        state.showingQueue = false
        state.openQueue(rows: [active])
        #expect(state.detent == .medium)
        state.showingQueue = false
        state.openQueue(rows: [active], expanded: true)
        #expect(state.detent == .large)
    }

    @MainActor @Test func failedAndUnverifiedFinishesGiveFeedbackOnce() {
        let state = MobileQueueState()
        let active = row("A001", state: .copying(progress: 40))
        let failure = row("A001", id: active.id, state: .failed, cause: "Drive full")
        state.update(previousRows: [], currentRows: [failure])
        #expect(state.errorFeedbackCount == 0)
        state.update(previousRows: [active], currentRows: [failure])
        state.update(previousRows: [failure], currentRows: [failure])
        #expect(state.errorFeedbackCount == 1)
        #expect(state.warningFeedbackCount == 0)
        let quick = row("A001", id: active.id, state: .copiedNotVerified)
        state.update(previousRows: [active], currentRows: [quick])
        state.update(previousRows: [quick], currentRows: [quick])
        #expect(state.warningFeedbackCount == 1)
        #expect(state.successFeedbackCount == 0)
    }

    @Test func emptyQueueIsHidden() {
        #expect(QueueAccessoryPresentation.make(queue: queue([])) == .hidden)
    }

    @Test func runningQueueShowsCurrentCardProgressAndWaitingCount() {
        let rows = [
            row("A001", state: .safeToErase),
            row("B002", state: .copying(progress: 50), progress: 0.5),
            row("C003", state: .waiting)
        ]
        let result = QueueAccessoryPresentation.make(
            queue: queue(rows),
            timeRemaining: "12 min"
        )

        #expect(result.title == "B002")
        #expect(result.detail == "Copying · 1 queued · 12 min left")
        #expect(result.activePercent == "50%")
        #expect(result.accessibilityLabel.contains("50%"))
        #expect(result.tone == .progress)
    }

    @Test func pauseKeepsPositionWithoutPromisingACompletionTime() {
        let active = row("B002", state: .copying(progress: 42), progress: 0.42)
        let waiting = QueueAccessoryPresentation.make(queue: queue([active]), timeRemaining: "12 min",
                                                      waitingForProgress: true)
        #expect(waiting.detail == "Copying · Waiting for progress")
        #expect(waiting.activePercent == "42%")
        #expect(waiting.attentionRecordID == nil)
        let paused = QueueAccessoryPresentation.make(queue: queue([active]), timeRemaining: "12 min",
                                                     isPaused: true)
        #expect(paused.title == "B002")
        #expect(paused.tone == .paused)
        #expect(paused.symbol == "pause.circle")
        #expect(paused.detail == "Paused")
        #expect(paused.activePercent == "42%")
        let preparing = QueueAccessoryPresentation.make(queue: queue([active]),
            timeRemaining: TransferProgressPresentation.estimatingTimeLeft)
        #expect(preparing.detail == "Copying")
        #expect(preparing.activePercent == "42%")
        let issue = QueueAccessoryPresentation.make(
            queue: queue([row("A001", state: .failed, cause: "Backup disconnected"), active]), isPaused: true)
        #expect(issue.tone == .failure)
    }

    @MainActor @Test func recheckingACardDoesNotRepeatTheSuccessAnnouncement() {
        let state = MobileQueueState()
        let first = row("A001", state: .safeToErase)
        let checking = row("A001", id: first.id, state: .needsAttention)
        state.update(previousRows: [], currentRows: [first])
        #expect(state.successFeedbackCount == 1)
        state.update(previousRows: [first], currentRows: [checking])
        #expect(state.flashedSafeRecordID == nil)
        state.update(previousRows: [checking], currentRows: [first])
        #expect(state.successFeedbackCount == 1)
        let next = row("A001", state: .safeToErase)
        state.update(previousRows: [first], currentRows: [first, next])
        #expect(state.successFeedbackCount == 2)
    }

    @MainActor @Test func sameNamedUnverifiedCardPreventsAnAmbiguousEraseAnnouncement() {
        let state = MobileQueueState()
        let first = row("UNTITLED", state: .safeToErase)
        let other = row("Untitled", state: .waiting)
        state.update(previousRows: [], currentRows: [first, other])
        #expect(state.flashedSafeRecordID == nil)
        #expect(state.successFeedbackCount == 0)
        state.update(previousRows: [first, other], currentRows: [first])
        #expect(state.successFeedbackCount == 0)
        let another = row("A002", state: .safeToErase)
        state.update(previousRows: [first], currentRows: [first, another])
        #expect(state.flashedSafeRecordID == another.id)
        state.update(previousRows: [first, another], currentRows: [first, another, row("A002", state: .waiting)])
        #expect(state.flashedSafeRecordID == nil)
    }

    @Test func previousCardNeverReplacesTheRunningCardAbovePauseAndCancel() {
        let safe = row("A001", state: .safeToErase)
        let result = QueueAccessoryPresentation.make(
            queue: queue([safe, row("B002", state: .copying(progress: 20), progress: 0.2)]),
            flashedSafeRecordID: safe.id
        )

        #expect(result.title == "B002")
        #expect(result.tone == .progress)
        #expect(result.activePercent == "20%")
        #expect(!result.accessibilityLabel.contains("safe to erase"))
        let finished = QueueAccessoryPresentation.make(queue: queue([safe]), flashedSafeRecordID: safe.id)
        #expect(finished.tone == .safeToErase)
        #expect(finished.title == "A001 · safe to erase")
    }

    @Test func failureAndReasonPersistAheadOfSafeFlash() {
        let failed = row("A001", state: .failed, cause: "Backup disconnected")
        let safe = row("B002", state: .safeToErase)
        let result = QueueAccessoryPresentation.make(
            queue: queue([failed, safe]),
            flashedSafeRecordID: safe.id,
            acknowledgedAttention: QueueAccessoryPresentation.attentionTokens(in: [failed])
        )

        #expect(result.title == "A001 · failed")
        #expect(result.detail == "Backup disconnected")
        #expect(result.tone == .failure)
        #expect(result.attentionRecordID == failed.id)
    }

    @Test func allVerifiedCardsSayAllCardsSafeToErase() {
        let result = QueueAccessoryPresentation.make(queue: queue([
            row("A001", state: .safeToErase),
            row("B002", state: .safeToErase)
        ]))

        #expect(result.title == "All cards safe to erase")
        #expect(result.detail == "2 of 2 verified")
        #expect(result.tone == .safeToErase)
    }

    @Test func warningStatesRemainVisible() {
        for state in [CardSafetyState.needsAttention, .copiedNotVerified, .interrupted] {
            let result = QueueAccessoryPresentation.make(queue: queue([
                row("A001", state: state, cause: "Check the transfer")
            ]))
            #expect(result.tone == .warning)
            #expect(result.detail == "Check the transfer")
        }
    }

    @Test func backgroundMessageAppearsInRunningSummary() {
        let result = QueueAccessoryPresentation.make(
            queue: queue([row("A001", state: .copying(progress: 20), progress: 0.2)]),
            backgroundMessage: TransferProgressPresentation.iOSBackgroundLimit
        )
        #expect(result.backgroundMessage == TransferProgressPresentation.iOSBackgroundLimit)
        #expect(result.accessibilityLabel.contains("Keep BitMatch open"))
    }

    @Test func quickCompletionWaitsUntilTheActiveCardFinishes() {
        let quick = row("A001", state: .copiedNotVerified)
        let running = row("B002", state: .copying(progress: 25), progress: 0.25)
        let duringRun = QueueAccessoryPresentation.make(queue: queue([quick, running]))
        let betweenCards = QueueAccessoryPresentation.make(
            queue: queue([quick, row("B002", state: .waiting)]),
            isQueueRunning: true
        )
        let afterRun = QueueAccessoryPresentation.make(queue: queue([quick]))

        #expect(duringRun.title == "B002")
        #expect(duringRun.tone == .progress)
        #expect(betweenCards.tone == .neutral)
        #expect(afterRun.tone == .warning)
        let finalizing = QueueAccessoryPresentation.make(queue: queue([quick]), isQueueRunning: true)
        #expect(finalizing.attentionRecordID == quick.id)
        #expect(finalizing.tone == .warning)
    }

    @Test func runningProgressAboveOneCannotClaimACompleteQueue() {
        let result = QueueAccessoryPresentation.make(queue: queue([
            row("A001", state: .copying(progress: 140), progress: 1.4)
        ]))
        #expect(result.activePercent == "99%")
        #expect(result.progressFraction == 0.99)
        #expect(result.tone == .progress)
    }

    @Test func sameRecordRealarmsAfterLeavingAndReenteringAProblemState() {
        let id = UUID()
        let failed = row("A001", id: id, state: .failed, cause: "Backup disconnected")
        let acknowledged = QueueAccessoryPresentation.attentionTokens(in: [failed])
        let active = row("A001", id: id, state: .copying(progress: 10), progress: 0.1)
        let cleared = QueueAccessoryPresentation.reconciledAcknowledgements(
            acknowledged,
            with: [active]
        )
        let failedAgain = row("A001", id: id, state: .failed, cause: "Backup disconnected")
        let result = QueueAccessoryPresentation.make(
            queue: queue([failedAgain]),
            acknowledgedAttention: cleared
        )
        #expect(cleared.isEmpty)
        #expect(result.tone == .failure)
        #expect(result.attentionRecordID == id)
    }

    @Test func changedProblemOnAcknowledgedRecordRealarmsImmediately() {
        let id = UUID()
        let firstProblem = row("A001", id: id, state: .failed, cause: "Backup disconnected")
        let changedProblem = row("A001", id: id, state: .needsAttention, cause: "One file failed")
        let result = QueueAccessoryPresentation.make(
            queue: queue([changedProblem, row("B002", state: .copying(progress: 20), progress: 0.2)]),
            acknowledgedAttention: QueueAccessoryPresentation.attentionTokens(in: [firstProblem])
        )
        #expect(result.tone == .warning)
        #expect(result.attentionRecordID == id)
        #expect(result.detail == "One file failed")
    }

    @Test func acknowledgedProblemRemainsVisibleWhenNothingIsRunning() {
        let interrupted = row("A001", state: .interrupted, cause: "Card disconnected")
        let result = QueueAccessoryPresentation.make(
            queue: queue([interrupted]),
            acknowledgedAttention: QueueAccessoryPresentation.attentionTokens(in: [interrupted])
        )
        #expect(result.tone == .warning)
        #expect(result.detail == "Card disconnected")
    }

    @MainActor @Test func admissionCueBelongsToTheAcceptedCardAndStopsWhenItStarts() {
        let current = row("A001", state: .verifying(progress: 64), progress: 0.64)
        let waiting = row("B002", state: .waiting)
        let added = row("C003", state: .waiting)
        let state = MobileQueueState()
        let rows = [current, waiting, added]
        state.update(previousRows: [], currentRows: rows)
        #expect(state.addedCardID == nil)
        state.didAdmit(added.id, rows: rows)
        let accessory = QueueAccessoryPresentation.make(queue: queue(rows), addedCardID: state.addedCardID)
        #expect(accessory.title == "A001")
        #expect(accessory.detail == "Verifying · 2 queued")
        #expect(accessory.addedCardName == "C003")
        #expect(accessory.activePercent == "64%")
        #expect(QueueAccessoryPresentation.make(queue: queue(rows), isPaused: true, addedCardID: added.id).addedCardName == nil)
        #expect(QueueAccessoryPresentation.make(queue: queue(rows), waitingForProgress: true, addedCardID: added.id).addedCardName == nil)
        #expect(QueueAccessoryPresentation.make(queue: queue([current])).progressFraction == accessory.progressFraction)
        let running = row("C003", id: added.id, state: .copying(progress: 0), progress: 0)
        state.update(previousRows: rows, currentRows: [running])
        #expect(state.addedCardID == nil)
        #expect(QueueAccessoryPresentation.make(queue: queue([running]), addedCardID: added.id).addedCardName == nil)
    }

    @Test func longQueueShowsCurrentNextAndNewestWithEveryWaitingCardReachable() {
        let active = row("A001", state: .copying(progress: 42), progress: 0.42)
        let waiting = (2...13).map { row("Roll \($0)", state: .waiting) }
        let rows = [active] + waiting
        let display = TransferQueueDisplay(rows: rows, pausedID: nil)
        #expect(display.visible.map(\.id) == [active.id, waiting[0].id, waiting[11].id])
        #expect(display.middleCount == 10)
        #expect(TransferQueueDisplay(rows: rows, pausedID: nil, expanded: true).visible == rows)
        #expect(TransferQueueDisplay(rows: rows, pausedID: nil, keepVisible: [waiting[4].id]).visible == rows)
    }

    private func queue(_ rows: [QueueSessionRow]) -> QueueSessionPresentation {
        QueueSessionPresentation(
            rows: rows,
            tally: QueueTally(),
            headerTitle: nil,
            headerDetail: nil,
            summaryTitle: nil,
            copySummary: "",
            ejectableCardIDs: [],
            showsExportReport: false,
            pausedCardID: nil,
            pausedTitle: nil,
            pausedCause: nil
        )
    }

    private func row(
        _ name: String,
        id: UUID = UUID(),
        state: CardSafetyState,
        progress: Double? = nil,
        cause: String? = nil
    ) -> QueueSessionRow {
        QueueSessionRow(
            id: id, cardName: name, evidence: nil, destinations: "Backup",
            safetyState: state, progressFraction: progress, action: nil, cause: cause,
            copySummary: name, outcome: nil, destinationNames: ["Backup"],
            verificationModeName: VerificationMode.standard.rawValue,
            estimatedWorkBytes: 100
        )
    }
}
