import Foundation
import Testing
@testable import BitMatch_iPad
import BitMatchEngine

struct QueueAccessoryPresentationTests {
    @MainActor @Test(arguments: [true, false])
    func cartAndTransferRestoreIdleTimerOnlyAfterLastOwner(original: Bool) {
        let cart = UUID(), copy = UUID()
        var disabled = original
        let wake = DisplayWakeRequests(read: { disabled }, write: { disabled = $0 })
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

    @Test func emptyQueueIsHidden() {
        #expect(QueueAccessoryPresentation.make(queue: queue([])) == .hidden)
    }

    @Test func runningQueueShowsCardPositionOverallPercentAndTimeLeft() {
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
        #expect(result.detail == "2 of 3 · 50% · 12 min left")
        #expect(result.tone == .progress)
    }

    @Test func pauseKeepsPositionWithoutPromisingACompletionTime() {
        let active = row("B002", state: .copying(progress: 42), progress: 0.42)
        let waiting = QueueAccessoryPresentation.make(queue: queue([active]), timeRemaining: "12 min",
                                                      waitingForProgress: true)
        #expect(waiting.detail == "1 of 1 · 42% · Waiting for progress")
        #expect(waiting.attentionRecordID == nil)
        let paused = QueueAccessoryPresentation.make(queue: queue([active]), timeRemaining: "12 min",
                                                     isPaused: true)
        #expect(paused.title == "Paused · B002")
        #expect(paused.tone == .paused)
        #expect(paused.symbol == "pause.circle")
        #expect(paused.detail == "1 of 1 · 42%")
        let preparing = QueueAccessoryPresentation.make(queue: queue([active]),
            timeRemaining: TransferProgressPresentation.estimatingTimeLeft)
        #expect(preparing.detail == "1 of 1 · 42% · Estimating…")
        let issue = QueueAccessoryPresentation.make(
            queue: queue([row("A001", state: .failed, cause: "Backup disconnected"), active]), isPaused: true)
        #expect(issue.tone == .failure)
    }

    @MainActor @Test func recheckingACardDoesNotRepeatTheSuccessAnnouncement() {
        let state = CompactQueuePresentationState()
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

    @Test func safeToEraseFlashTemporarilyReplacesRunningProgress() {
        let safe = row("A001", state: .safeToErase)
        let result = QueueAccessoryPresentation.make(
            queue: queue([safe, row("B002", state: .copying(progress: 20), progress: 0.2)]),
            flashedSafeRecordID: safe.id
        )

        #expect(result.title == "A001 · safe to erase")
        #expect(result.tone == .safeToErase)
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
    }

    @Test func runningProgressAboveOneCannotClaimACompleteQueue() {
        let result = QueueAccessoryPresentation.make(queue: queue([
            row("A001", state: .copying(progress: 140), progress: 1.4)
        ]))
        #expect(result.detail == "1 of 1 · 99%")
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
