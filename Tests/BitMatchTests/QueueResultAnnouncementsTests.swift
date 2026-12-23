import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// The spoken results shared by Mac, iPad and iPhone.
struct QueueResultAnnouncementsTests {
    private func row(_ name: String = "A001", id: UUID = UUID(), state: CardSafetyState, cause: String? = nil) -> QueueSessionRow {
        QueueSessionRow(
            id: id, cardName: name, evidence: nil, destinations: "Backup",
            safetyState: state, progressFraction: nil, action: nil, cause: cause,
            copySummary: name, outcome: nil, destinationNames: ["Backup"],
            verificationModeName: VerificationMode.standard.rawValue
        )
    }

    private func update(_ announcements: inout QueueResultAnnouncements, from old: [QueueSessionRow],
                        to new: [QueueSessionRow]) -> QueueResultAnnouncements.Results {
        announcements.update(previous: old.map(QueueRowTransitionState.init), current: new)
    }

    @Test func aSafeResultIsSpokenOnceAndNotAgainAfterARecheck() {
        var announcements = QueueResultAnnouncements()
        let running = row(state: .verifying(progress: 99))
        let safe = row(id: running.id, state: .safeToErase)
        let held = row(id: running.id, state: .needsAttention, cause: "Verify again before erasing")
        let first = update(&announcements, from: [running], to: [safe])
        #expect(first.safeText == "A001 is safe to erase")
        #expect(first.finishedText == nil)
        let withdrawn = update(&announcements, from: [safe], to: [held])
        #expect(withdrawn.safeText == nil)
        #expect(withdrawn.finishedText?.contains("not safe to erase") == true)
        let restored = update(&announcements, from: [held], to: [safe])
        #expect(restored.safeText == nil && restored.finishedText == nil)
    }

    @Test func aFailureIsSpokenOnceWithItsCause() {
        var announcements = QueueResultAnnouncements()
        let running = row(state: .copying(progress: 40))
        let failed = row(id: running.id, state: .failed, cause: "Drive full")
        let first = update(&announcements, from: [running], to: [failed])
        #expect(first.safeText == nil)
        #expect(first.finishedText?.contains("A001") == true)
        #expect(first.finishedText?.contains("not safe to erase, Drive full") == true)
        #expect(update(&announcements, from: [failed], to: [failed]).finishedText == nil)
    }

    @Test func rowsThatHadFinishedBeforeListeningStayQuiet() {
        var announcements = QueueResultAnnouncements()
        let restored = row(state: .needsAttention)
        let safe = row(id: restored.id, state: .safeToErase)
        let result = update(&announcements, from: [restored], to: [safe])
        #expect(result.safeText == nil && result.finishedText == nil)
        #expect(update(&announcements, from: [], to: [row("B001", state: .failed)]).finishedText == nil)
    }

    @Test func aSharedCardNameIsNeverCalledSafe() {
        var announcements = QueueResultAnnouncements()
        let running = row("UNTITLED", state: .verifying(progress: 99))
        let safe = row("UNTITLED", id: running.id, state: .safeToErase)
        let other = row("Untitled", state: .waiting)
        #expect(update(&announcements, from: [running, other], to: [safe, other]).safeText == nil)
        #expect(update(&announcements, from: [safe, other], to: [safe]).safeText == nil)
    }

    /// The Mac list only hears about changes this value can see.
    @Test func theObservedStateChangesWithTheVerdict() {
        let safe = row(state: .safeToErase)
        let held = row(id: safe.id, state: .needsAttention)
        #expect(QueueRowTransitionState(safe) != QueueRowTransitionState(held))
    }
}
