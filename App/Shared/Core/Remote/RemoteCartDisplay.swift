import Foundation
import BitMatchEngine

/// A status screen only. Never derive permission to eject a card from progress.
struct RemoteCartDisplay {
    let host: String
    let source: String
    let title: String
    let paused: Bool
    let fraction: Double?
    let detail: String?
    let timeRemaining: String?
    let issue: String?
    let backups: [String]
    let waiting: Int

    /// `isSafeToErase` is the Mac's live word on the last finished transfer.
    init(snapshot: RemoteSnapshot, sample: RemoteProgressSample?, isSafeToErase: Bool = false) {
        host = snapshot.hostName
        waiting = snapshot.queue.filter { $0.stateRaw == LocalTransferState.queued.rawValue }.count
        paused = snapshot.operationID != nil && snapshot.controls?.paused == true
        let running = snapshot.queue.first { $0.stateRaw == LocalTransferState.running.rawValue }
        let selected = snapshot.controls?.selectedSourceName
            ?? snapshot.cards.first { $0.id == snapshot.selectedCardID }?.name
        if let operation = snapshot.operationID {
            let sample = sample.flatMap { $0.operationID == operation ? $0 : nil }
            let display = sample?.display
            source = running?.title ?? selected ?? "Current transfer"
            title = paused ? "Paused" : display?.title ?? (sample == nil ? "Waiting for progress" : "In progress")
            fraction = display?.fraction.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
            var lines: [String] = []
            if let sample, sample.progress.totalFiles > 0 {
                lines.append("\(sample.progress.filesProcessed) of \(sample.progress.totalFiles) files")
            }
            if !paused {
                if let speed = display?.speed { lines.append(speed) }
            }
            timeRemaining = paused ? nil : display?.timeRemaining.map {
                $0 == TransferProgressPresentation.estimatingTimeLeft ? $0 : "\($0) left to copy"
            }
            detail = lines.isEmpty ? nil : lines.joined(separator: "   ·   ")
            issue = display?.issue ?? snapshot.controls?.message
            // A pause snapshot can precede the next progress sample. The
            // previous drive strings may still say "Copying".
            backups = paused ? [] : (display?.destinations ?? [])
        } else {
            fraction = nil
            timeRemaining = nil
            backups = []
            issue = snapshot.controls?.message
            if snapshot.cancellationTargetID != nil || running != nil {
                source = running?.title ?? selected ?? "Transfer"
                title = snapshot.controls?.stopping == true ? "Stopping" : "Preparing"
                detail = nil
            } else if let outcome = snapshot.outcome {
                source = outcome.title
                title = isSafeToErase ? "Safe to erase" : "Last transfer"
                detail = outcome.message
            } else {
                source = selected ?? "No card selected"
                title = "Standing by"
                detail = snapshot.readinessWording
            }
        }
    }
}
