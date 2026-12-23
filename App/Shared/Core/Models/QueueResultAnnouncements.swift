import Foundation

/// Which queue results VoiceOver should hear, on Mac, iPad and iPhone.
/// A restored row, a normal eject and a pending recheck are quiet.
struct QueueResultAnnouncements {
    struct Results {
        let safe: QueueSessionRow?
        let finished: [QueueSessionRow]

        var safeText: String? { safe.map { $0.cardName + " is safe to erase" } }
        var finishedText: String? {
            finished.isEmpty ? nil : finished.map(\.accessibilityStatus).joined(separator: ". ")
        }
    }

    private var announcedSafeIDs: Set<UUID> = []
    private var hasBaseline = false

    mutating func update(previous: [QueueRowTransitionState], current: [QueueSessionRow]) -> Results {
        if !hasBaseline {
            // Rows that had finished before anyone was listening are history,
            // even if a recheck brings their claim back.
            hasBaseline = true
            announcedSafeIDs.formUnion(previous.filter(\.isFinished).map(\.id))
        }
        // Refreshing an existing verification can hide the claim and bring
        // it back. That is not another completed transfer.
        announcedSafeIDs.formUnion(previous.filter(\.isSafe).map(\.id))
        announcedSafeIDs.formIntersection(current.map(\.id))
        let newlySafe = current.filter { $0.safetyState == .safeToErase && !announcedSafeIDs.contains($0.id) }
        announcedSafeIDs.formUnion(newlySafe.map(\.id))

        // Speak the actual result once, including a later withdrawn claim.
        // The drive can go before its eject ends, so wait for the end.
        let eligible = Set(previous.lazy.filter {
            !$0.isFinished || $0.isSafe || $0.isRechecking || $0.isEjecting
        }.map(\.id))
        return Results(
            // A spoken name alone cannot distinguish two cards named UNTITLED.
            // Suppress ambiguous announcements, even after the other card leaves.
            safe: newlySafe.first { QueueAccessoryPresentation.canAnnounceSafe($0, among: current) },
            finished: current.filter {
                eligible.contains($0.id) && $0.isFinished && !$0.isEjecting && $0.safetyState != .safeToErase
                    // A person who heard "safe" must hear that it no longer holds.
                    && ($0.liveHold == nil || ($0.liveHold == .notConnected && announcedSafeIDs.contains($0.id)))
            }
        )
    }
}
