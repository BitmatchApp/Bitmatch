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
}
