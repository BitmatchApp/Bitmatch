import Foundation

struct QueueAttentionToken: Hashable, Sendable {
    let recordID: UUID
    let state: String
    let reason: String?
}

/// The iPhone and iPad queue bar. Green is reserved for `.safeToErase` verdicts.
struct QueueAccessoryPresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case neutral, progress, paused, safeToErase, warning, failure
    }

    let title: String
    let detail: String?
    let backgroundMessage: String?
    let symbol: String
    let tone: Tone
    let progressFraction: Double?
    let attentionRecordID: UUID?
    var addedCardName: String? = nil

    var activePercent: String? {
        guard tone == .progress || tone == .paused else { return nil }
        return progressFraction.map(Self.percent)
    }

    var isVisible: Bool { !title.isEmpty }
    var accessibilityLabel: String {
        [title, detail, activePercent, addedCardName.map { "\($0) queued" }, backgroundMessage]
            .compactMap { $0 }.joined(separator: ". ")
    }

    static let hidden = Self(
        title: "", detail: nil, backgroundMessage: nil, symbol: "tray",
        tone: .neutral, progressFraction: nil, attentionRecordID: nil
    )

    static func canAnnounceSafe(_ row: QueueSessionRow, among rows: [QueueSessionRow]) -> Bool {
        row.safetyState == .safeToErase && !rows.contains {
            $0.id != row.id && $0.safetyState != .safeToErase
                && $0.cardName.localizedCaseInsensitiveCompare(row.cardName) == .orderedSame
        }
    }

    static func make(
        queue: QueueSessionPresentation,
        timeRemaining: String? = nil,
        isPaused: Bool = false,
        waitingForProgress: Bool = false,
        backgroundMessage: String? = nil,
        flashedSafeRecordID: UUID? = nil,
        addedCardID: UUID? = nil,
        liveTitle: String? = nil,
        acknowledgedAttention: Set<QueueAttentionToken> = [],
        isQueueRunning: Bool = false
    ) -> Self {
        guard !queue.rows.isEmpty else { return .hidden }

        let running = queue.rows.first(where: \QueueSessionRow.isRunning)
        let waiting = queue.rows.filter(\.isEditable)
        let problems = queue.rows.filter { row in
            if row.isNeutralResult { return false }
            return switch row.safetyState {
            case .copiedNotVerified: running == nil && (!isQueueRunning || waiting.isEmpty)
            case .needsAttention, .failed, .interrupted: true
            default: false
            }
        }
        let unacknowledgedProblem = problems.first {
            guard let token = attentionToken(for: $0) else { return true }
            return !acknowledgedAttention.contains(token)
        }

        // The blocker owns the next decision even if a different card also failed.
        let blocker = problems.first { $0.id == queue.pausedCardID }
        if let problem = blocker ?? unacknowledgedProblem ?? (running == nil ? problems.first : nil) {
            return problemPresentation(problem)
        }

        let added = waiting.first(where: { $0.id == addedCardID })?.cardName
        // Never put an earlier card's erase claim above another card's controls.
        if running == nil, waiting.isEmpty, let flashedSafeRecordID,
           let row = queue.rows.first(where: {
               $0.id == flashedSafeRecordID && canAnnounceSafe($0, among: queue.rows)
           }) {
            return Self(
                title: "\(row.cardName) · safe to erase",
                detail: queuePosition(of: row.id, rows: queue.rows),
                backgroundMessage: nil,
                symbol: "checkmark.circle.fill",
                tone: .safeToErase,
                progressFraction: nil,
                attentionRecordID: nil
            )
        }

        if let running {
            // The bar names this card and gives its ETA. Queuing another
            // card, even with unknown size, cannot reset this percentage.
            let fraction = running.progressFraction.flatMap {
                $0.isFinite ? min(0.99, max(0, $0)) : nil
            }
            var details = [isPaused ? "Paused" : (liveTitle ?? running.queueLabel)]
            if !waiting.isEmpty { details.append("\(waiting.count) queued") }
            if !isPaused, waitingForProgress {
                details.append("Waiting for progress")
            } else if !isPaused, let timeRemaining,
                      timeRemaining != TransferProgressPresentation.estimatingTimeLeft {
                details.append("\(timeRemaining) left")
            }
            return Self(
                title: running.cardName,
                detail: details.joined(separator: " · "),
                backgroundMessage: backgroundMessage,
                symbol: isPaused ? "pause.circle" : "arrow.triangle.2.circlepath",
                tone: isPaused ? .paused : .progress,
                progressFraction: fraction,
                attentionRecordID: nil,
                addedCardName: isPaused || waitingForProgress ? nil : added
            )
        }

        if queue.rows.allSatisfy({ $0.safetyState == .safeToErase }) {
            return Self(
                title: "All cards safe to erase",
                detail: "\(queue.rows.count) of \(queue.rows.count) verified",
                backgroundMessage: nil,
                symbol: "checkmark.circle.fill",
                tone: .safeToErase,
                progressFraction: 1,
                attentionRecordID: nil
            )
        }

        if waiting.isEmpty, let hold = queue.rows.first(where: { $0.liveHold == .rechecking })?.liveHold
            ?? queue.rows.first(where: { $0.liveHold != nil })?.liveHold {
            return Self(title: hold.title, detail: queue.rows.count > 1 ? queue.tally.text : hold.guidance,
                backgroundMessage: nil, symbol: hold.symbol, tone: .neutral,
                progressFraction: nil, attentionRecordID: nil)
        }
        if queue.rows.allSatisfy({ $0.safetyState == .safeToErase || $0.selectedFilesVerified }) {
            return Self(title: "Selected files verified", detail: "Keep the card.",
                backgroundMessage: nil, symbol: "checkmark.circle", tone: .neutral,
                progressFraction: nil, attentionRecordID: nil)
        }

        return Self(
            title: waiting.count == 1 ? "1 card in queue" : "\(waiting.count) cards in queue",
            detail: waiting.first.map { "Up next · \($0.cardName)" } ?? queue.summaryTitle,
            backgroundMessage: nil,
            symbol: "tray.full",
            tone: .neutral,
            progressFraction: nil,
            attentionRecordID: nil,
            addedCardName: waiting.count > 1 ? added : nil
        )
    }

    static func weightedProgress(rows: [QueueSessionRow]) -> Double? {
        guard !rows.isEmpty, rows.allSatisfy({ $0.estimatedWorkBytes.map { $0.isFinite && $0 > 0 } == true }) else { return nil }
        let total = rows.reduce(0.0) { $0 + ($1.estimatedWorkBytes ?? 0) }
        let done = rows.reduce(0.0) { sum, row in
            let fraction = row.isFinished ? 1.0 : (row.isRunning ? min(0.99, max(0, row.progressFraction ?? 0)) : 0)
            return sum + (row.estimatedWorkBytes ?? 0) * fraction
        }
        return min(0.99, max(0, done / total))
    }

    private static func problemPresentation(_ row: QueueSessionRow) -> Self {
        let failure = row.safetyState == .failed
        return Self(
            title: "\(row.cardName) · \(row.statusText.lowercased())",
            detail: row.cause,
            backgroundMessage: nil,
            symbol: failure ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
            tone: failure ? .failure : .warning,
            progressFraction: nil,
            attentionRecordID: row.id
        )
    }

    static func attentionTokens(in rows: [QueueSessionRow]) -> Set<QueueAttentionToken> {
        Set(rows.compactMap(attentionToken(for:)))
    }

    static func reconciledAcknowledgements(
        _ acknowledged: Set<QueueAttentionToken>,
        with rows: [QueueSessionRow]
    ) -> Set<QueueAttentionToken> {
        acknowledged.intersection(attentionTokens(in: rows))
    }

    private static func attentionToken(for row: QueueSessionRow) -> QueueAttentionToken? {
        if row.isNeutralResult { return nil }
        return switch row.safetyState {
        case .copiedNotVerified, .needsAttention, .failed, .interrupted:
            QueueAttentionToken(recordID: row.id, state: row.statusText, reason: row.cause)
        default:
            nil
        }
    }

    private static func queuePosition(of id: UUID, rows: [QueueSessionRow]) -> String? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
        return "\(index + 1) of \(rows.count)"
    }

    private static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded(.down)))%"
    }
}
