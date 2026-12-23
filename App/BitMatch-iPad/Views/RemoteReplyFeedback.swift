import BitMatchEngine
import SwiftUI

/// The words Remote shows, and VoiceOver speaks, for a reply from the Mac.
enum RemoteReplyFeedback {
    /// nil when there is nothing to report here: the command ran, or the
    /// setup changed and the caller explains that itself.
    static func text(for outcome: RemoteCommandOutcome) -> String? {
        switch outcome {
        case .done: nil
        case .pending: "The Mac is still handling this request."
        case .unknown(let reason): "Check the Mac before trying again. " + reason
        case .rejected(let cause):
            switch cause {
            case .hostRefused(let text), .unsupported(let text), .notSafeToErase(let text): text
            case .staleRevision, .mediaChanged: nil
            case .unauthorized, .contentMismatch: "The Mac refused this command."
            }
        }
    }

    /// Reviewing leaves the card paused until the queue starts again, so say
    /// what to do next. Start queue is offered only while cards wait and
    /// nothing runs.
    static func reviewed(_ snapshot: RemoteSnapshot) -> String {
        let canStart = snapshot.operationID == nil && snapshot.queue.contains { $0.stateRaw == "queued" }
        return canStart ? "Reviewed. Tap Start queue to continue." : "Reviewed."
    }

    static func startNotice(_ confirmation: RemoteStartConfirmation?) -> String? {
        switch confirmation {
        case .unconfirmed: "Start may have reached the Mac. Check progress or transfer history before starting again."
        case .accepted: "The Mac accepted the earlier Start request. Check progress or history for the result."
        case .refused: "The Mac declined the earlier Start request. Review the setup before trying again."
        case .sending, nil: nil
        }
    }

    /// The result to speak when a card finishes while this device watches.
    /// Both snapshots must be live and from one session, and the card must
    /// have been unfinished in the first. A reconnect, or an older result
    /// that reappears after a History change, stays silent.
    static func newResult(from old: RemoteSnapshot?, to new: RemoteSnapshot?) -> String? {
        guard let old, let new, old.host == new.host, old.session == new.session,
              let outcome = new.outcome, outcome != old.outcome else { return nil }
        let unfinished = ["queued", "running"]
        if let before = old.queue.first(where: { $0.recordID == outcome.recordID }) {
            guard unfinished.contains(before.stateRaw),
                  !new.queue.contains(where: { $0.recordID == outcome.recordID && unfinished.contains($0.stateRaw) })
            else { return nil }
        } else {
            // Project cards run outside the queue.
            guard old.operationID != nil, old.controls?.project?.enabled == true,
                  old.outcome?.recordID != outcome.recordID else { return nil }
        }
        return outcome.title + ". " + outcome.message
    }
}

/// Speaks a late Start reply, and a card that finishes while Remote is open.
struct RemoteReplyAnnouncements: ViewModifier {
    @ObservedObject var remote: RemoteCoordinatorView

    private var liveSnapshot: RemoteSnapshot? { remote.connection == .live ? remote.snapshot : nil }

    func body(content: Content) -> some View {
        content
            .onChange(of: liveSnapshot) { old, new in
                if let result = RemoteReplyFeedback.newResult(from: old, to: new) {
                    AccessibilityNotification.Announcement(result).post()
                }
            }
            .onChange(of: remote.startConfirmation) { _, confirmation in
                if let notice = RemoteReplyFeedback.startNotice(confirmation) {
                    AccessibilityNotification.Announcement(notice).post()
                }
            }
    }
}
