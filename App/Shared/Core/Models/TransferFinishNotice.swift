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

    init(title: String, body: String, kind: TransferNotificationKind) {
        self.title = title
        self.body = body
        self.kind = kind
    }

    /// True for the notice of one card. Every warning ends differently.
    var callsCardSafe: Bool { kind != .attention && title.hasSuffix(" is safe to erase") }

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
                kind: kind
            )
        }
        return make(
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
                kind: kind
            )
        case .copiedNotVerified:
            guard kind != .queuedCardSuccess else { return nil }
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

    static func resultNotSaved(card: String) -> TransferFinishNotice {
        .init(title: "\(card.isEmpty ? "The card" : card): keep the card",
              body: "BitMatch could not save the result. Open BitMatch to review it. Do not erase the card.",
              kind: .attention)
    }

    /// The next card is still waiting, and the queue does not go on by itself.
    static func queueStopped(_ reason: String) -> TransferFinishNotice {
        .init(title: "Queue stopped", body: reason, kind: .attention)
    }

    static func queueFinished(title: String, tally: String) -> TransferFinishNotice {
        .init(title: "\(title): \(tally)", body: "", kind: .queueFinished)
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
