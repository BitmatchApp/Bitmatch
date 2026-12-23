import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// What the queue says about a stopped, finished or failed card.
struct QueueStatusWordingTests {
    private static func row(
        _ name: String = "A001", id: UUID = UUID(), state: CardSafetyState,
        action: QueueRowAction? = nil, cause: String? = nil, endedAt: Date? = nil
    ) -> QueueSessionRow {
        QueueSessionRow(
            id: id, cardName: name, evidence: nil, destinations: "Backup",
            safetyState: state, progressFraction: nil, action: action, cause: cause,
            copySummary: name, outcome: nil, destinationNames: ["Backup"],
            verificationModeName: VerificationMode.standard.rawValue, endedAt: endedAt
        )
    }

    @Test func anEndedTransferWithIssuesIsFinishedNotPaused() {
        let ended = Self.row(state: .needsAttention, cause: "3 files failed on Backup", endedAt: Date(timeIntervalSince1970: 1_000))
        #expect(ended.metaLine().hasPrefix("Finished "))
        #expect(ended.metaLine().hasSuffix("3 files failed on Backup"))
        #expect(!ended.metaLine().contains("Paused"))
        // The journal has not settled this one, so it must not be called finished.
        let open = Self.row(state: .needsAttention, cause: "3 files failed on Backup")
        #expect(open.metaLine() == "Paused · 3 files failed on Backup")
    }

    @Test func failedCardsAreRedInTheHeader() {
        let tally = QueueTally(safeToErase: 1, copiedNotVerified: 1, needsAttention: 1, copyFailures: 2,
                               verificationFailures: 1, notStarted: 3)
        let tints = tally.queueHeaderText.components(separatedBy: " · ").map(QueueTally.headerTint(for:))
        #expect(tints == [.green, .amber, .red, .red, nil, nil])
        #expect(QueueTally.headerTint(for: "1 selected transfer verified") == nil)
    }

    @Test func reviewingThePausedCardOffersResume() {
        let paused = UUID()
        #expect(!QueueCommandPolicy.showsResume(
            hasSessionStarted: true, waitingCount: 2, pausedRecordID: paused, reviewedIDs: []))
        #expect(!QueueCommandPolicy.showsResume(
            hasSessionStarted: true, waitingCount: 2, pausedRecordID: paused, reviewedIDs: [UUID()]))
        #expect(QueueCommandPolicy.showsResume(
            hasSessionStarted: true, waitingCount: 2, pausedRecordID: paused, reviewedIDs: [paused]))
        #expect(!QueueCommandPolicy.showsResume(
            hasSessionStarted: true, waitingCount: 0, pausedRecordID: paused, reviewedIDs: [paused]))
    }

    @Test func theStripStopsAskingForAReviewThatIsDone() {
        let paused = Self.row(state: .failed, action: .review)
        let waiting = [Self.row("A002", state: .waiting), Self.row("A003", state: .waiting)]
        func strip(_ rows: [QueueSessionRow], reviewed: Bool) -> String? {
            QueueSessionPresentation(
                rows: rows, tally: QueueTally(), headerTitle: nil, headerDetail: nil, summaryTitle: nil,
                copySummary: "", ejectableCardIDs: [], showsExportReport: false, pausedCardID: paused.id,
                pausedTitle: nil, pausedCause: nil, pausedStripText: "Review A001."
            ).pauseStripText(isReviewed: reviewed)
        }
        #expect(strip([paused] + waiting, reviewed: false) == "Review A001.")
        #expect(strip([paused] + waiting, reviewed: true) == "Keep A001. 2 cards are still waiting.")
        #expect(strip([paused, waiting[0]], reviewed: true) == "Keep A001. 1 card is still waiting.")
        #expect(strip([paused], reviewed: true) == nil)
    }

    @Test func aStoppedQueueGivesItsReasonOnce() {
        let message = "Finish editing the next card, then resume the queue."
        let paused = UUID()
        #expect(QueueCommandPolicy.stopReason(message: message, queueIsRunning: false, waitingCount: 1) == message)
        #expect(QueueCommandPolicy.stopReason(message: message, queueIsRunning: true, waitingCount: 1) == nil)
        #expect(QueueCommandPolicy.stopReason(message: message, queueIsRunning: false, waitingCount: 0) == nil)
        #expect(QueueCommandPolicy.stopReason(message: nil, queueIsRunning: false, waitingCount: 1) == nil)
        // The strip and the row speak for an unreviewed card.
        #expect(QueueCommandPolicy.stopReason(
            message: message, queueIsRunning: false, waitingCount: 1, pausedRecordID: paused) == nil)
        // After review, a refused Resume still explains itself.
        #expect(QueueCommandPolicy.stopReason(
            message: message, queueIsRunning: false, waitingCount: 1, pausedRecordID: paused,
            pausedSummary: "Card disconnected", reviewedIDs: [paused]) == message)
        #expect(QueueCommandPolicy.stopReason(
            message: "Card disconnected", queueIsRunning: false, waitingCount: 1, pausedRecordID: paused,
            pausedSummary: "Card disconnected", reviewedIDs: [paused]) == nil)
    }

    @Test func anEjectFailureNamesItsCardAndClearsAlone() {
        let first = Self.row("A001", state: .safeToErase, action: .eject)
        let second = Self.row("B001", state: .safeToErase, action: .eject)
        var failures = QueueEjectFailures()
        failures.record("In use.", for: first.id)
        failures.record("Busy.", for: second.id)
        #expect(failures.lines(in: [first, second]) == ["A001: In use.", "B001: Busy."])
        // BitMatch ejected it since, for example on a second try.
        let ejected = Self.row("A001", id: first.id, state: .safeToErase, action: .ejected)
        #expect(failures.lines(in: [ejected, second]) == ["B001: Busy."])
        failures.begin(first.id)
        #expect(failures.lines(in: [first, second]) == ["B001: Busy."])
        #expect(failures.lines(in: [first]).isEmpty)
    }

    @Test func anEjectFailureGoesWhenItsCardIsUnplugged() {
        let first = Self.row("A001", state: .safeToErase, action: .eject)
        let second = Self.row("B001", state: .safeToErase, action: .eject)
        var failures = QueueEjectFailures()
        failures.updateConnectedVolumes(["card-a", "card-b", "backup"])
        failures.begin(first.id, volumeID: "card-a")
        failures.record("In use.", for: first.id)
        failures.begin(second.id, volumeID: "card-b")
        failures.record("Busy.", for: second.id)

        // A row that stops offering Eject while its card is connected keeps the reason.
        let unconfirmed = Self.row("A001", id: first.id, state: .safeToErase, action: .review)
        failures.updateConnectedVolumes(["card-a", "card-b"])
        #expect(failures.lines(in: [unconfirmed, second]) == ["A001: In use.", "B001: Busy."])

        failures.updateConnectedVolumes(["card-b"])
        #expect(failures.lines(in: [unconfirmed, second]) == ["B001: Busy."])
        // Reconnecting does not bring the old error back.
        failures.updateConnectedVolumes(["card-a", "card-b"])
        #expect(failures.lines(in: [first, second]) == ["B001: Busy."])
    }

    @Test func anEjectErrorArrivingAfterTheCardLeftIsNotShown() {
        let row = Self.row("A001", state: .safeToErase, action: .review)
        var failures = QueueEjectFailures()
        failures.updateConnectedVolumes(["card-a"])
        failures.begin(row.id, volumeID: "card-a")
        failures.updateConnectedVolumes([])
        failures.record("The card or a backup may have changed.", for: row.id)
        #expect(failures.lines(in: [row]).isEmpty)
        // Without a listed volume there is no proof the card left, so keep it.
        failures.begin(row.id, volumeID: "card-z")
        failures.record("In use.", for: row.id)
        #expect(failures.lines(in: [row]) == ["A001: In use."])
    }
}
