// TransferFinishNotice.swift - What the "transfer finished" notification says.
import Foundation
import BitMatchEngine

/// The notification sent when a transfer ends while BitMatch is in the
/// background. Only a real success says the card is safe to erase
/// (Promise 2).
struct TransferFinishNotice: Equatable, Sendable {
    let title: String
    let body: String
    let kind: TransferNotificationKind
    /// The history records it speaks about, so it can be taken back.
    private(set) var cards: [UUID] = []
    /// It calls at least one card safe to erase. Such a notice may stay only
    /// while BitMatch still checks its cards. Any other one is a warning or
    /// harmless.
    let saysSafeToErase: Bool

    init(title: String, body: String, kind: TransferNotificationKind, cards: [UUID] = [], saysSafeToErase: Bool = false) {
        self.title = title
        self.body = body
        self.kind = kind
        self.cards = cards
        self.saysSafeToErase = saysSafeToErase
    }

    /// The name in Notification Center. A newer notice about the same card
    /// takes the place of the older one.
    var name: String {
        guard let first = cards.first else { return UUID().uuidString }
        return kind == .queueFinished ? "queue.\(first.uuidString)" : Self.name(card: first)
    }

    static func name(card: UUID) -> String { "card.\(card.uuidString)" }

    /// Use only a settled journal record. The executor may report success
    /// before the journal has persisted its plan and final verdict.
    static func make(record: LocalTransferRecord, kind: TransferNotificationKind,
                     priorSourceFault: Bool = false, lineageIncomplete: Bool = false) -> TransferFinishNotice? {
        guard record.state != .queued, record.state != .running,
              let state = TransferOutcomePresentation.recordedState(for: record) else { return nil }
        if TransferOutcomePresentation.hasVerifiedSelectedFiles(record), !priorSourceFault, !lineageIncomplete {
            let names = record.resultDestinationURLs.map { TransferOutcomePresentation.destinationDriveName($0) }
            return .init(
                title: "\(record.title): selected files verified",
                body: "Finished on \(naturalList(names)). Keep the card.",
                kind: kind, cards: [record.id]
            )
        }
        var notice = make(
            state: state,
            sourceName: record.title,
            destinations: record.resultDestinationURLs,
            // A skipped Finder view file is not an issue: the record's state
            // above is safe only when its skips are proven.
            issueCount: record.results.filter { !$0.isSuccessStatus && !$0.isSkippedFinderMetadata }.count,
            kind: kind,
            priorSourceFault: priorSourceFault,
            lineageIncomplete: lineageIncomplete,
            independentDestinationCount: record.independentDestinationCount
        )
        notice?.cards = [record.id]
        return notice
    }

    /// `nil` while a transfer is active or has not started. `kind` is how
    /// the finish is routed (standalone or queued card); anything that is
    /// not safe or a clean Quick copy is always an attention notice.
    static func make(
        state: OperationState,
        sourceName: String,
        destinations: [URL],
        issueCount: Int,
        kind: TransferNotificationKind,
        priorSourceFault: Bool = false,
        lineageIncomplete: Bool = false,
        independentDestinationCount: Int? = nil
    ) -> TransferFinishNotice? {
        let card = sourceName.isEmpty ? "The card" : sourceName
        let verdict = completionVerdict(state: state, issueCount: issueCount)
        let resolvedSafetyState = CardSafetyState.make(state: state, verdict: verdict)
        // A verified retry does not clear an earlier attempt's source fault.
        let safetyState = (priorSourceFault || lineageIncomplete) && resolvedSafetyState == .safeToErase
            ? CardSafetyState.needsAttention : resolvedSafetyState
        switch safetyState {
        case .safeToErase:
            return .init(
                title: "\(card) is safe to erase",
                body: "\(card) is safe to erase. " + verifiedBackups(
                    folders: destinations.count, independent: independentDestinationCount),
                kind: kind, saysSafeToErase: true
            )
        case .copiedNotVerified:
            return .init(title: "\(card) was copied without checksum verification", body: "Do not erase the card.", kind: kind)
        case .needsAttention:
            return .init(title: "\(card): keep the card",
                         body: "The transfer finished but needs review. Open BitMatch to see why. Do not erase the card.", kind: .attention)
        case .failed:
            return .init(title: "\(card): keep the card",
                         body: "The transfer failed. Open BitMatch to review it. Do not erase the card.", kind: .attention)
        case .interrupted:
            return .init(title: "\(card): keep the card",
                         body: "The transfer stopped before it finished. Open BitMatch to review it. Do not erase the card.", kind: .attention)
        case .waiting, .preparing, .copying, .verifying, .finishing:
            return nil
        }
    }

    /// iOS ended the background time during a copy.
    static let copyPausedInBackground = TransferFinishNotice(
        title: "Copy paused", body: "Open BitMatch and tap Resume to continue. Do not erase the card.", kind: .attention
    )

    /// iOS ended the background time while BitMatch wrote records or reports.
    static let copyUnfinishedInBackground = TransferFinishNotice(
        title: "Copy not finished", body: "Open BitMatch to let it finish. Do not erase the card.", kind: .attention
    )

    /// iPhone and iPad start the next card only while BitMatch is open.
    static let queuePausedInBackground = TransferFinishNotice(
        title: "Queue paused", body: "Open BitMatch to continue with the next card.", kind: .attention
    )

    /// The Mac queues plugged-in cards by itself; this one it could not.
    static func cardNotQueued(_ name: String) -> TransferFinishNotice {
        .init(title: "\(name) was not added to the queue",
              body: "Open BitMatch to add it. Do not erase the card.", kind: .attention)
    }

    static func resultNotSaved(id: UUID, card: String) -> TransferFinishNotice {
        .init(title: "\(card.isEmpty ? "The card" : card): keep the card",
              body: "BitMatch could not save the result. Open BitMatch to review it. Do not erase the card.",
              kind: .attention, cards: [id])
    }

    /// The next card is still waiting, and the queue does not go on by itself.
    static func queueStopped(_ reason: String) -> TransferFinishNotice {
        .init(title: "Queue stopped", body: reason, kind: .attention)
    }

    static func queueFinished(title: String, tally: String, cards: [UUID] = [], saysSafeToErase: Bool) -> TransferFinishNotice {
        .init(title: "\(title): \(tally)", body: "", kind: .queueFinished, cards: cards, saysSafeToErase: saysSafeToErase)
    }

    /// Folders that share a disk are not separate backups. Zero means the
    /// disks could not be told apart, so only the folders are counted.
    private static func verifiedBackups(folders: Int, independent: Int?) -> String {
        guard let independent, independent < folders else {
            return "\(folders) \(folders == 1 ? "backup" : "backups") verified."
        }
        let verified = "\(folders) \(folders == 1 ? "folder" : "folders") verified."
        guard independent > 0 else { return verified }
        return verified + " They count as \(independent) \(independent == 1 ? "backup" : "backups")."
    }

    private static func completionVerdict(state: OperationState, issueCount: Int) -> CompletionVerdict {
        switch state {
        case .completed(let info) where info.success && issueCount == 0: return .success
        case .completed(let info) where info.copiedNotVerified && issueCount == 0: return .copiedNotVerified
        case .completed: return .issues
        case .failed: return .failed
        default: return .issues
        }
    }

    private static func naturalList(_ values: [String]) -> String {
        switch values.count {
        case 0: return "the selected destinations"
        case 1: return values[0]
        case 2: return "\(values[0]) and \(values[1])"
        default: return values.dropLast().joined(separator: ", ") + ", and " + values.last!
        }
    }
}
