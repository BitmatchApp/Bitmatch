import Foundation
import BitMatchEngine

enum QueueRowAction: Equatable, Sendable {
    case eject
    case review
    case ejected
    case ejecting
    case removed
}

/// The running row's second and third lines (queue polish plan, task 8).
struct RunningRowDetail: Equatable, Sendable {
    let metaLine: String
    let currentFile: String?
    let timeAndRate: String?
    var phase: ProgressPhase?
    var title: String?
}

struct QueueSessionRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let cardName: String
    let evidence: String?
    let destinations: String
    private(set) var safetyState: CardSafetyState
    let progressFraction: Double?
    private(set) var action: QueueRowAction?
    private(set) var cause: String?
    private(set) var copySummary: String
    private(set) var outcome: TransferOutcomePresentation?
    let destinationNames: [String]
    let verificationModeName: String
    /// Progress estimate only; nil for old or unmeasured queue records.
    var estimatedWorkBytes: Double? = nil
    /// When the transfer settled; nil while it is waiting or running.
    var endedAt: Date? = nil
    /// Earlier attempts of the same card, oldest first. Their journal records stay.
    private(set) var earlierAttemptIDs: [UUID] = []
    /// Which stage a failed transfer stopped in; nil unless `safetyState == .failed`.
    var failureStage: FailureStage? = nil

    /// The card that was pulled out mid-copy is connected again.
    fileprivate(set) var cardReturned = false

    /// Retry sits on the row itself. The verdict is unchanged: keep the card.
    var offersRetry: Bool {
        cardReturned && action == .review && safetyState != .safeToErase && outcome?.canRetry == true
    }

    enum FailureStage: Equatable, Sendable { case copy, verify }

    /// Queue wording: says what to do with the card. History keeps `safetyState.title`.
    var queueLabel: String {
        if let liveHold { return liveHold.title }
        if selectedFilesVerified { return "Selected files verified" }
        switch safetyState {
        case .waiting: return "Queued"
        case .preparing, .copying, .finishing: return "Copying"
        case .verifying: return "Verifying"
        case .safeToErase: return "Safe to erase"
        case .copiedNotVerified: return "Copied, not verified"
        case .needsAttention, .interrupted: return "Keep the card"
        case .failed: return failureStage == .verify ? "Didn't verify" : "Didn't copy"
        }
    }

    var queueSymbol: String {
        if let liveHold { return liveHold.symbol }
        if selectedFilesVerified { return "checkmark.circle" }
        return switch safetyState {
        case .waiting: "clock"
        case .preparing, .copying, .verifying, .finishing: "arrow.triangle.2.circlepath"
        case .safeToErase: "checkmark.circle.fill"
        case .copiedNotVerified: "circle.lefthalf.filled"
        case .needsAttention, .interrupted: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    /// `<state word> <time> · <reason or backups> · <size>`; empty segments are dropped.
    /// Running states keep the one-line status until the running row is reworked.
    func metaLine(now: Date = Date(), calendar: Calendar = .current, destinationsShownBelow: Bool = false,
                  waitingPosition: Int? = nil) -> String {
        if isRunning { return oneLineStatus(timeRemaining: nil) }
        let word: String
        var needsReason = false
        if offersRetry {
            return ["Unfinished", "The card is back. Retry to finish the copy", evidenceSize]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        switch isNeutralResult ? CardSafetyState.safeToErase : safetyState {
        case .safeToErase: word = "Verified"
        case .copiedNotVerified: word = "Copied"
        case .needsAttention:
            // A run that ended cannot be resumed. Only a card the journal
            // still has open, with no end time, is paused.
            word = endedAt == nil ? "Paused" : "Finished"
            needsReason = true
        case .interrupted: word = "Interrupted"; needsReason = true
        case .failed: word = "Stopped"; needsReason = true
        default:
            if let waitingPosition {
                word = waitingPosition == 1 ? "Up next" : "No. \(waitingPosition) in queue"
            } else {
                word = "Queued"
            }
        }
        var lead = word
        if safetyState != .waiting, let endedAt {
            let time = Self.timeText(endedAt, calendar: calendar)
            lead = destinationsShownBelow && showsSafeHero ? time : word + " " + time
        }
        let middle = needsReason
            ? cause.map(QueueSessionPresentation.plainCause) ?? ""
            : (destinationsShownBelow ? "" : destinationNames.joined(separator: ", "))
        return [lead, middle, evidenceSize].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var evidenceSize: String {
        evidence.flatMap { text in text.range(of: " · ").map { String(text[$0.upperBound...]) } } ?? ""
    }

    private static let timeFormatters = TimeFormatterCache()

    private static func timeText(_ date: Date, calendar: Calendar) -> String {
        timeFormatters.string(from: date, calendar: calendar)
    }

    /// The journal remains running through a pause and report writing. The
    /// badge and its supporting line must reflect the live phase together.
    func runningDetail(progress: OperationProgress?, live: TransferProgressPresentation) -> RunningRowDetail? {
        guard isRunning else { return nil }
        var detail: RunningRowDetail?
        switch live.phase {
        case .paused:
            detail = RunningRowDetail(metaLine: live.detail ?? live.title, currentFile: nil, timeAndRate: nil)
        case .preparing, .resuming, .finishing, .writingReports, .stopping:
            detail = RunningRowDetail(metaLine: live.destinationNames.joined(separator: ", "), currentFile: nil,
                                      timeAndRate: live.timeRemaining == nil ? nil : "Estimating…")
        case .copying, .verifying:
            if live.waitingForProgress {
                detail = RunningRowDetail(metaLine: "Waiting for progress · Keep drives connected",
                                          currentFile: nil, timeAndRate: nil)
            } else {
                detail = runningDetail(progress: progress, timeRemaining: live.timeRemaining, rate: live.speed,
                                       names: live.destinationNames)
            }
        }
        detail?.phase = live.phase
        detail?.title = live.title
        return detail
    }

    /// Phase, backups, file and pace for the one running row; nil otherwise.
    /// `rate` is the averaged copy rate the expanded screen shows
    /// (`TransferProgressPresentation.speed`); the raw sample is never used.
    func runningDetail(
        progress: OperationProgress?, timeRemaining: String?, rate: String? = nil, names: [String]? = nil
    ) -> RunningRowDetail? {
        guard isRunning else { return nil }
        let destinationNames = names.flatMap { $0.isEmpty ? nil : $0 } ?? self.destinationNames
        let size = progress?.totalBytes.map(ByteCountPresentation.fileSize)
            ?? evidence.flatMap { text in text.range(of: " · ").map { String(text[$0.upperBound...]) } }
        func joined(_ parts: [String?]) -> String { parts.compactMap { $0 }.joined(separator: " · ") }
        let meta: String
        switch safetyState {
        case .copying:
            meta = joined(["Copying to " + destinationNames.joined(separator: ", "), size])
        case .verifying:
            // Drives are read back at the same time. Naming one could get
            // another unplugged while it is still in use.
            let count = destinationNames.count
            let what = count > 1 ? "\(count) destinations" : destinationNames.first
            meta = joined([what.map { "Verifying \($0)" } ?? "Verifying", size])
        case .finishing:
            meta = joined(["Finishing", size])
        default:
            meta = "Preparing"
        }
        let file = (progress?.isASCMHL == true ? nil : progress?.currentFile)
            .map { ($0 as NSString).lastPathComponent }
            .flatMap { $0.isEmpty ? nil : $0 }
        let rate = rate == TransferProgressPresentation.estimating ? nil : rate
        let timeAndRate: String?
        if timeRemaining == TransferProgressPresentation.estimatingTimeLeft {
            timeAndRate = "Estimating…"
        } else {
            let parts = [timeRemaining.map { $0.hasPrefix("<") ? $0 : "About \($0)" }, rate].compactMap { $0 }
            timeAndRate = parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        return RunningRowDetail(metaLine: meta, currentFile: file, timeAndRate: timeAndRate)
    }

    var isEditable: Bool { safetyState == .waiting }
    var isRunning: Bool { safetyState.isActiveQueueState }
    var isFinished: Bool { !isEditable && !isRunning }
    var isEjecting: Bool { action == .ejecting }
    var showsSafeHero: Bool { outcome?.safetyState == .safeToErase }
    var selectedFilesVerified: Bool { outcome?.selectedFilesVerified == true }
    var statusTint: CardSafetyTint { outcome?.tint ?? safetyState.tint }
    var liveHold: TransferOutcomePresentation.LiveHold? { outcome?.liveHold }
    var isNeutralResult: Bool { selectedFilesVerified || liveHold != nil }
    var statusSymbol: String { liveHold?.symbol ?? (selectedFilesVerified ? "checkmark.circle" : safetyState.symbol) }
    var waitingDestinationText: String {
        destinationNames.isEmpty ? destinations : destinationNames.joined(separator: " + ")
    }
    var compactWaitingText: String { "\(cardName) → \(waitingDestinationText)" }
    var waitingText: String {
        "\(compactWaitingText) · \(verificationModeName)"
    }

    var statusText: String {
        if let liveHold { return liveHold.title }
        if selectedFilesVerified { return "Selected files verified" }
        return safetyState == .copiedNotVerified
            ? "Copied, not verified: size check only"
            : safetyState.title
    }

    var accessibilityStatus: String {
        if let liveHold { return "\(cardName), \(liveHold.title). \(liveHold.guidance)" }
        let warning = selectedFilesVerified ? ". Keep the card." : safetyState.isSafe ? "" : ", not safe to erase"
        return "\(cardName), \(statusText)\(warning)" + (cause.map { ", \($0)" } ?? "")
    }

    /// The part of `cause` that the expanded row's verdict line does not
    /// already say, so a stop reason is never shown twice.
    func causeBeyond(_ detail: String) -> String? {
        guard let cause, !detail.localizedCaseInsensitiveContains(cause) else { return nil }
        let notice = TransferLibraryPresentation.partialFileNotice
        guard cause.hasSuffix(notice) else { return cause }
        var reason = cause.dropLast(notice.count).trimmingCharacters(in: .whitespaces)
        if reason.hasSuffix(".") { reason.removeLast() }
        return detail.localizedCaseInsensitiveContains(reason) ? notice : cause
    }

    func oneLineStatus(timeRemaining: String? = nil) -> String {
        let prefix = compactWaitingText
        if isRunning {
            let progress = progressFraction.flatMap { value in
                value.isFinite ? " \(Int((min(max(value, 0), 0.99) * 100).rounded(.down)))%" : nil
            } ?? ""
            let measuredTime = timeRemaining == TransferProgressPresentation.estimatingTimeLeft
                ? nil
                : timeRemaining
            let remaining = measuredTime.map { " · \($0) left" } ?? ""
            let phase: String
            switch safetyState {
            case .copying: phase = "Copying"
            case .verifying: phase = "Verifying"
            case .finishing: phase = "Finishing"
            case .preparing: phase = "Preparing"
            default: phase = safetyState.title
            }
            return "\(prefix) · \(phase)\(progress)\(remaining)"
        }
        if let outcome { return outcome.finishTitle }
        return "\(waitingText) · Waiting"
    }

    fileprivate func withholdingLiveClaim(_ hold: TransferOutcomePresentation.LiveHold? = nil) -> Self {
        guard safetyState == .safeToErase else { return self }
        var row = self
        row.safetyState = .needsAttention
        row.outcome = outcome?.withholdingLiveClaim(hold)
        row.cause = hold == nil ? "Verify again before erasing" : nil
        row.copySummary = row.outcome?.copySummary ?? "Keep the card"
        // Keep the physical status visible without extending the live verdict after unmount.
        // The drive can go before the eject ends. A change still asks for a review.
        if isEjecting && hold != nil { return row }
        if action != .ejected && action != .removed { row.action = hold == nil ? .review : nil }
        return row
    }

    fileprivate func withEarlierAttempts(_ ids: [UUID]) -> Self {
        var row = self
        row.earlierAttemptIDs = ids
        return row
    }

    /// A cached finish describes evidence, never whether the card is still
    /// connected. Reapply that live capability on every presentation.
    fileprivate func showingSource(
        isMounted: Bool, isEjected: Bool, isEjecting: Bool = false, isRemoved: Bool = false
    ) -> Self {
        var row = self
        if selectedFilesVerified { row.action = nil; return row }
        if isRemoved && isEjected && safetyState.canEject { row.action = .removed }
        else if isEjecting && safetyState.canEject { row.action = .ejecting }
        else if isEjected && safetyState.canEject { row.action = .ejected }
        else if safetyState.canEject && isMounted { row.action = .eject }
        else if safetyState == .copiedNotVerified || safetyState == .needsAttention
            || safetyState == .failed || safetyState == .interrupted { row.action = .review }
        else { row.action = nil }
        return row
    }
}

/// Row transitions used by completion heroes and spoken results.
/// Progress and phase text still render, without rechecking those actions.
struct QueueRowTransitionState: Equatable, Sendable {
    let id: UUID
    let isRunning: Bool
    let showsSafeHero: Bool
    let isFinished: Bool
    let isSafe: Bool
    let isRechecking: Bool
    let isEjecting: Bool

    init(_ row: QueueSessionRow) {
        id = row.id
        isRunning = row.isRunning
        showsSafeHero = row.showsSafeHero
        isFinished = row.isFinished
        isSafe = row.safetyState == .safeToErase
        isRechecking = row.liveHold == .rechecking
        isEjecting = row.isEjecting
    }
}

struct QueueTally: Equatable, Sendable {
    var safeToErase = 0
    var selectedFilesVerified = 0
    var ejected = 0
    var rechecking = 0
    var verifiedAtTransfer = 0
    var copiedNotVerified = 0
    var needsAttention = 0
    var copyFailures = 0
    var verificationFailures = 0
    var interrupted = 0
    var notStarted = 0

    /// Header words match the row labels; zero counts are omitted.
    var queueHeaderText: String {
        var parts: [String] = []
        append(safeToErase, singular: "safe to erase", plural: "safe to erase", to: &parts)
        appendSelectedTransfers(to: &parts)
        append(needsAttention + interrupted, singular: "to review", plural: "to review", to: &parts)
        appendFailures(to: &parts)
        append(copiedNotVerified, singular: "copied, not verified", plural: "copied, not verified", to: &parts)
        append(notStarted, singular: "queued", plural: "queued", to: &parts)
        return parts.joined(separator: " · ")
    }

    /// The colour of one part of `queueHeaderText`. Nil means quiet gray.
    static func headerTint(for part: String) -> CardSafetyTint? {
        if part.hasSuffix("safe to erase") { return .green }
        if part.hasSuffix("to review") { return .amber }
        if part.hasSuffix("didn't copy") || part.hasSuffix("didn't verify") { return .red }
        return nil
    }

    var text: String {
        var parts: [String] = []
        append(safeToErase, singular: "safe to erase", plural: "safe to erase", to: &parts)
        appendSelectedTransfers(to: &parts)
        append(copiedNotVerified, singular: "copied, not verified", plural: "copied, not verified", to: &parts)
        append(needsAttention, singular: "to review", plural: "to review", to: &parts)
        appendFailures(to: &parts)
        append(interrupted, singular: "interrupted", plural: "interrupted", to: &parts)
        append(notStarted, singular: "queued", plural: "queued", to: &parts)
        return parts.joined(separator: " · ")
    }

    private func appendFailures(to parts: inout [String]) {
        append(copyFailures, singular: "didn't copy", plural: "didn't copy", to: &parts)
        append(verificationFailures, singular: "didn't verify", plural: "didn't verify", to: &parts)
    }

    // Each row represents a transfer, even for a folder with many files.
    private func appendSelectedTransfers(to parts: inout [String]) {
        append(ejected, singular: "ejected", plural: "ejected", to: &parts)
        append(rechecking, singular: "rechecking", plural: "rechecking", to: &parts)
        append(verifiedAtTransfer, singular: "verified at transfer", plural: "verified at transfer", to: &parts)
        append(selectedFilesVerified, singular: "selected transfer verified", plural: "selected transfers verified", to: &parts)
    }

    private func append(_ count: Int, singular: String, plural: String, to parts: inout [String]) {
        guard count > 0 else { return }
        parts.append("\(count) \(count == 1 ? singular : plural)")
    }
}

struct QueueSessionPresentation: Equatable, Sendable {
    let rows: [QueueSessionRow]
    let tally: QueueTally
    let headerTitle: String?
    let headerDetail: String?
    let summaryTitle: String?
    let copySummary: String
    let ejectableCardIDs: [UUID]
    let showsExportReport: Bool
    let pausedCardID: UUID?

    /// The one card the Mac's bottom bar names. Its Retry is for this card only.
    var barRow: QueueSessionRow? {
        rows.first { $0.id == pausedCardID } ?? rows.first(where: \.offersRetry)
            ?? rows.first { $0.action == .review } ?? rows.first(where: \.isEditable)
            ?? rows.filter(\.isFinished).max { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }
    }

    let pausedTitle: String?
    let pausedCause: String?
    /// One line for the amber strip; the actions live on the paused row.
    var pausedStripText: String? = nil

    struct RemoveConfirmation: Equatable {
        let title: String
        let message: String
    }

    /// nil when every backup verified, even if that can't be rechecked now, so removing it needs no question.
    static func removeConfirmation(for row: QueueSessionRow) -> RemoveConfirmation? {
        guard !row.safetyState.isSafe, row.liveHold != .ejected, row.liveHold != .notConnected else { return nil }
        return RemoveConfirmation(
            title: "Remove \(row.cardName) from the queue?",
            message: "It isn't safe to erase yet. Files already copied stay on the backups."
        )
    }

    var isMultiCard: Bool { rows.count >= 2 }
    var hasStarted: Bool { rows.contains { $0.safetyState != .waiting } }
    var hasWaitingCards: Bool { rows.contains { $0.isEditable } }
    var showsQueueSummary: Bool { summaryTitle != nil }
    var showsEjectAllButton: Bool { ejectableCardIDs.count >= 2 }
    var showsClearFinished: Bool { rows.contains(where: \.isFinished) }

    /// Review answers the first line. It never clears the card, so the strip
    /// keeps saying so while other cards still wait for Resume queue.
    func pauseStripText(isReviewed: Bool) -> String? {
        guard isReviewed else { return pausedStripText }
        let waiting = rows.filter(\.isEditable).count
        guard waiting > 0, let name = rows.first(where: { $0.id == pausedCardID })?.cardName else { return nil }
        return "Keep \(name). \(waiting) \(waiting == 1 ? "card is" : "cards are") still waiting."
    }

    /// A menu may stay open while a live verdict changes or the row is cleared.
    func finishedSummary(for id: UUID) -> String? {
        rows.first { $0.id == id && $0.isFinished }?.copySummary
    }

    static func make(
        records: [LocalTransferRecord],
        sessionIDs: Set<UUID>,
        sessionRecordIDsInOrder: [UUID]? = nil,
        progress: OperationProgress?,
        mountedSourceIDs: Set<UUID>,
        ejectedSourceIDs: Set<UUID> = [],
        ejectingSourceIDs: Set<UUID> = [],
        removedSourceIDs: Set<UUID> = [],
        pausedRecordID: UUID? = nil,
        now: Date = Date(),
        /// Terminal rows derived from this exact journal snapshot. The journal
        /// owns invalidation; ordinary callers keep the pure uncached path.
        unconfirmedIDs: Set<UUID> = [],
        /// Unconfirmed only because something is unplugged or the app reopened.
        notConnectedIDs: Set<UUID> = [],
        recheckingIDs: Set<UUID> = [],
        /// Cards pulled mid-copy that are connected again.
        returnedCardIDs: Set<UUID> = [],
        completedRows: [UUID: QueueSessionRow] = [:],
        onCompletedRowBuilt: (() -> Void)? = nil
    ) -> Self {
        // A restored queue uses its persisted order. Legacy callers and old
        // sessions fall back to the journal's inverse order because the
        // journal prepends new records and moves the next card to its end.
        let recordsByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let session: [LocalTransferRecord]
        if let sessionRecordIDsInOrder {
            session = sessionRecordIDsInOrder.compactMap { recordsByID[$0] }
        } else {
            session = records.reversed().filter { sessionIDs.contains($0.id) }
        }
        let runningID = session.first(where: { $0.state == .running })?.id
        // A repeated attempt keeps its actual position in the run order.
        // Carry earlier unresolved attempts with it for review and removal.
        // Never absorb a waiting, running or queue-blocking record.
        var attempts: [(record: LocalTransferRecord, earlier: [UUID])?] = []
        var lastAttempt: [String: Int] = [:]
        for record in session {
            let key = attemptKey(for: record)
            var earlier: [UUID] = []
            if let index = lastAttempt[key], let prior = attempts[index],
               prior.record.id != pausedRecordID,
               collapsesIntoLaterAttempt(prior.record, in: records, completedRow: completedRows[prior.record.id],
                                         onDerived: onCompletedRowBuilt) {
                earlier = prior.earlier + [prior.record.id]
                attempts[index] = nil
            }
            lastAttempt[key] = attempts.count
            attempts.append((record, earlier))
        }
        let results = attempts.compactMap { attempt -> QueueSessionRow? in
            guard let attempt else { return nil }
            let record = attempt.record
            if record.state != .queued, record.state != .running,
               let completed = completedRows[record.id] {
                return completed.withEarlierAttempts(attempt.earlier).showingSource(
                    isMounted: mountedSourceIDs.contains(record.id),
                    isEjected: ejectedSourceIDs.contains(record.id),
                    isEjecting: ejectingSourceIDs.contains(record.id),
                    isRemoved: removedSourceIDs.contains(record.id)
                )
            }
            if record.state != .queued, record.state != .running {
                onCompletedRowBuilt?()
            }
            return makeRow(
                record: record,
                history: records,
                progress: record.id == runningID ? progress : nil,
                isMounted: mountedSourceIDs.contains(record.id),
                isEjected: ejectedSourceIDs.contains(record.id),
                isEjecting: ejectingSourceIDs.contains(record.id),
                isRemoved: removedSourceIDs.contains(record.id),
                isPausedOnProblem: pausedRecordID == record.id,
                earlierAttemptIDs: attempt.earlier
            )
        }
        let rows = results.map { row in
            if returnedCardIDs.contains(row.id),
               let record = recordsByID[row.id], canRetryWhenCardReturns(record, in: records) {
                var row = row
                row.cardReturned = true
                return row
            }
            if row.action == .ejected || row.action == .removed {
                return row.withholdingLiveClaim(.ejected)
            }
            if recheckingIDs.contains(row.id) { return row.withholdingLiveClaim(.rechecking) }
            if unconfirmedIDs.contains(row.id) {
                return row.withholdingLiveClaim(notConnectedIDs.contains(row.id) ? .notConnected : nil)
            }
            return row
        }
        var tally = QueueTally()
        for row in rows {
            if row.liveHold == .ejected { tally.ejected += 1; continue }
            if row.liveHold == .rechecking { tally.rechecking += 1; continue }
            if row.liveHold == .notConnected { tally.verifiedAtTransfer += 1; continue }
            if row.selectedFilesVerified {
                tally.selectedFilesVerified += 1
                continue
            }
            switch row.safetyState {
            case .safeToErase: tally.safeToErase += 1
            case .copiedNotVerified: tally.copiedNotVerified += 1
            case .needsAttention: tally.needsAttention += 1
            case .failed:
                if row.failureStage == .verify { tally.verificationFailures += 1 }
                else { tally.copyFailures += 1 }
            case .interrupted: tally.interrupted += 1
            case .waiting: tally.notStarted += 1
            case .preparing, .copying, .verifying, .finishing: break
            }
        }
        let running = rows.first { $0.safetyState.isActiveQueueState }
        let finishedCount = rows.filter { $0.safetyState != .waiting && $0.id != running?.id }.count
        let waitingCount = rows.filter { $0.safetyState == .waiting }.count
        // The row supplies the live phase, including pauses and report writing.
        let detail = running.map { _ -> String in
            let total = finishedCount + waitingCount + 1
            return total == 1 ? "1 card" : "Card \(finishedCount + 1) of \(total)"
        }
        let title = running.map { "\($0.safetyState.title.components(separatedBy: " ").first ?? "Copying") \($0.cardName)" }
        let paused = pausedRecordID.flatMap { id in rows.first { $0.id == id } }
        let hasWaiting = rows.contains { $0.safetyState == .waiting }
        let hasRunCard = rows.contains { $0.safetyState != .waiting }
        let summaryTitle: String?
        if running == nil && rows.count >= 2 && hasRunCard {
            if !hasWaiting && tally.safeToErase == rows.count {
                let noun = rows.count == 1 ? "card" : "cards"
                summaryTitle = "\(rows.count) \(noun) safe to erase"
            } else {
                summaryTitle = tally.text
            }
        } else {
            summaryTitle = nil
        }
        let components = Calendar.current.dateComponents([.hour, .minute], from: now)
        let time = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
        let summaryPrefix = summaryTitle == nil ? "Queue" : (hasWaiting ? "Queue stopped" : "Queue finished")
        let firstLine = "\(summaryPrefix) \(time) · \(tally.text)"
        return Self(
            rows: rows,
            tally: tally,
            headerTitle: title,
            headerDetail: detail,
            summaryTitle: summaryTitle,
            copySummary: ([firstLine] + rows.map(\.copySummary)).joined(separator: "\n"),
            ejectableCardIDs: rows.filter { $0.safetyState.canEject && mountedSourceIDs.contains($0.id) && !ejectedSourceIDs.contains($0.id) && !ejectingSourceIDs.contains($0.id) }.map(\.id),
            showsExportReport: session.contains {
                $0.reportSettings.makeReport && $0.state != .queued && $0.state != .running
                    && !$0.summary.localizedCaseInsensitiveContains("report could not be saved")
            },
            pausedCardID: paused?.id,
            pausedTitle: paused.map { row in
                let state: String
                switch row.safetyState {
                case .failed: state = "failed"
                case .interrupted: state = "was interrupted"
                default: state = "needs attention"
                }
                return "Queue paused — \(row.cardName) \(state)"
            },
            pausedCause: paused?.cause.map(deduplicatedCause),
            pausedStripText: paused.map {
                $0.offersRetry ? "\($0.cardName) is back. Retry to finish the copy."
                    : "Paused at \($0.cardName). Keep that card until you review it."
            }
        )
    }

    /// Only a card that was pulled out, with nothing else wrong, can be
    /// retried without a review.
    static func canRetryWhenCardReturns(_ record: LocalTransferRecord, in history: [LocalTransferRecord]) -> Bool {
        guard TransferLibraryPresentation.actions(for: record, history: history).retry else { return false }
        let problems = record.results.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection && !$0.isSkippedFinderMetadata }
        return !problems.isEmpty
            && problems.allSatisfy { $0.failureReason == ResultFailureReason.sourceNotConnected.rawValue }
    }

    /// The card a record belongs to: its volume and folder identity when known,
    /// else its source path. A volume ID alone would merge two folders of one disk.
    /// A record with a device-free file identifier keys on it plus the folder's
    /// birth time (full precision, so a reused identifier on a folder born in
    /// the same second never merges two cards), which is why repeated attempts
    /// at one card survive a remount as one row. Older records keep the
    /// device-bearing form; the two forms can never alias.
    static func attemptKey(for record: LocalTransferRecord) -> String {
        guard let volumeID = record.source.volumeID else { return record.source.url.path }
        if let fileID = record.source.fileID, let born = record.source.creationDate {
            return "\(volumeID)/file:\(fileID)/\(born.timeIntervalSinceReferenceDate)"
        }
        guard let resourceID = record.source.resourceID else { return record.source.url.path }
        return "\(volumeID)/\(resourceID)"
    }

    /// Judged by what the user sees, not the journal state: a completed run
    /// that still needs attention is as unsettled as a failed one.
    /// `completedRow` holds the same verdict from the same snapshot.
    private static func collapsesIntoLaterAttempt(
        _ record: LocalTransferRecord, in records: [LocalTransferRecord],
        completedRow: QueueSessionRow?, onDerived: (() -> Void)?
    ) -> Bool {
        guard record.state != .queued, record.state != .running else { return false }
        if completedRow == nil { onDerived?() }
        switch completedRow?.safetyState ?? TransferLibraryPresentation.safetyState(for: record, in: records) {
        case .needsAttention, .failed, .interrupted, .copiedNotVerified: return true
        default: return false
        }
    }

    /// The cached value contains only presentation fields, not the source
    /// record or its potentially large result array.
    static func completedRow(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> QueueSessionRow? {
        guard record.state != .queued, record.state != .running else { return nil }
        return makeRow(record: record, history: records, progress: nil, isMounted: false, isEjected: false)
    }

    private static func makeRow(
        record: LocalTransferRecord,
        history: [LocalTransferRecord],
        progress: OperationProgress?,
        isMounted: Bool,
        isEjected: Bool,
        isEjecting: Bool = false,
        isRemoved: Bool = false,
        isPausedOnProblem: Bool = false,
        earlierAttemptIDs: [UUID] = []
    ) -> QueueSessionRow {
        let activeFraction = progress.flatMap { value -> Double? in
            guard record.state == .running, !isPausedOnProblem, value.overallProgress.isFinite else { return nil }
            return min(max(value.overallProgress, 0), 0.99)
        }
        let state: CardSafetyState
        if record.state == .running && isPausedOnProblem {
            // The queue paused on this card but the journal has not settled it yet.
            // It needs the user, so it is not a running card.
            state = .needsAttention
        } else if record.state == .running {
            // A completed file-work stage is not a finished transfer. MHL,
            // report writing and journal settlement can still fail or stop.
            let percent = activeFraction.map { Int(($0 * 100).rounded(.down)) }
            switch progress?.currentStage {
            case .copying: state = .copying(progress: percent)
            case .verifying: state = .verifying(progress: percent)
            case .generating, .completed: state = .finishing(progress: percent)
            default: state = .preparing
            }
        } else {
            state = TransferLibraryPresentation.safetyState(for: record, in: history)
        }
        let qualifiedSelection = TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history)
        // Skipped Finder view files were never copied, so they are not counted.
        let countedRows = qualifiedSelection
            ? record.results.filter { !$0.isOmittedBySelection }
            : record.results.filter { !$0.isSkippedFinderMetadata }
        let paths = Dictionary(grouping: countedRows, by: \.path)
        let recordedBytes = TransferByteCount.total(paths.values.lazy.compactMap { $0.first?.size })
        let count = paths.isEmpty ? max(0, progress?.totalFiles ?? 0) : paths.count
        // Recorded results are authoritative: a zero-byte total names genuinely
        // empty content ("Empty"), it never falls back to live progress.
        let bytes = paths.isEmpty ? progress?.totalBytes.flatMap { $0 >= 0 ? $0 : nil } : recordedBytes
        let evidence: String?
        if count > 0, let bytes {
            evidence = "\(count) \(count == 1 ? "file" : "files") · \(ByteCountPresentation.fileSize(bytes))"
        } else if count > 0 {
            evidence = "\(count) \(count == 1 ? "file" : "files")"
        } else {
            evidence = nil
        }
        let destinationNames = record.resultDestinationURLs.map { TransferOutcomePresentation.destinationDriveName($0) }
        let cause = qualifiedSelection ? nil : cause(for: record, state: state, history: history)
        let outcome = finishedOutcome(for: record, state: state, history: history)
        let allFilesReused = state == .safeToErase
            && !record.results.isEmpty
            && record.results.allSatisfy { $0.isVerifiedStatus && $0.wasReused }
        return QueueSessionRow(
            id: record.id,
            cardName: record.title,
            evidence: evidence,
            destinations: destinationSummary(destinationNames),
            safetyState: state,
            progressFraction: activeFraction,
            action: nil,
            cause: cause,
            copySummary: TransferOutcomePresentation.makeCopySummary(
                safetyState: state,
                cardName: record.title,
                sourceBytes: bytes,
                destinations: destinationNames,
                algorithm: TransferOutcomePresentation.algorithmLabel(record.verificationMode),
                reason: cause,
                allFilesReused: allFilesReused,
                selectedFilesVerified: outcome?.selectedFilesVerified == true
            ),
            outcome: outcome,
            destinationNames: destinationNames,
            verificationModeName: record.verificationMode.rawValue,
            estimatedWorkBytes: estimatedWorkBytes(for: record),
            endedAt: record.endedAt,
            earlierAttemptIDs: earlierAttemptIDs,
            failureStage: state == .failed
                ? (record.results.contains { ResultOutcome(statusText: $0.status) == .checksumMismatch } ? .verify : .copy)
                : nil
        ).showingSource(
            isMounted: isMounted, isEjected: isEjected, isEjecting: isEjecting, isRemoved: isRemoved
        )
    }

    static func estimatedWorkBytes(for record: LocalTransferRecord) -> Double? {
        guard let bytes = record.estimatedSourceBytes, bytes >= 0 else { return nil }
        let destinations = Double(record.destinations.count)
        let destinationPasses = record.verificationMode == .quick ? 0.0 : (record.verificationMode == .paranoid ? 2.0 : 1.0)
        let sourcePasses = record.verificationMode == .thorough ? 2.0 : (record.verificationMode == .paranoid ? 1 + destinations : 1.0)
        let handoffPasses = record.generateASCMHL && record.verificationMode != .quick ? destinations : 0
        return max(1, Double(bytes)) * (sourcePasses + destinations * (1 + destinationPasses) + handoffPasses)
    }

    private static func finishedOutcome(
        for record: LocalTransferRecord,
        state: CardSafetyState,
        history: [LocalTransferRecord]
    ) -> TransferOutcomePresentation? {
        guard record.state != .queued, record.state != .running else { return nil }
        let concern = SourceFaultLineage.mediaConcern(for: record, in: history)
        let displayedReason = (record.state == .completed && concern != nil
            ? TransferLibraryPresentation.recordingReviewMessage(for: record, in: history) : nil)
            ?? TransferOutcomePresentation.recordedCompletionReason(for: record)
        let operationState: OperationState
        switch state {
        case .safeToErase:
            operationState = .completed(.init(success: true, message: displayedReason))
        case .copiedNotVerified:
            operationState = .completed(.init(success: false, message: displayedReason, copiedNotVerified: true))
        case .needsAttention:
            operationState = .completed(.init(success: false, message: displayedReason))
        case .failed:
            operationState = .failed
        case .interrupted:
            operationState = .cancelled
        case .waiting, .preparing, .copying, .verifying, .finishing:
            return nil
        }
        // The banner counts what the mode checked; skipped Finder view files
        // are named on their own (`TransferOutcomePresentation`).
        let uniqueFiles = Dictionary(grouping: record.results.filter { !$0.isSkippedFinderMetadata }, by: \.path)
            .values.compactMap(\.first)
        let sourceBytes = TransferByteCount.total(uniqueFiles.lazy.map(\.size))
        let issueCount = record.results.filter { !$0.isSuccessStatus && !$0.isOmittedBySelection }.count
        let duration = record.startedAt.flatMap { started in record.endedAt.map { $0.timeIntervalSince(started) } }
        let lineage = SourceFaultLineage.assess(for: record, in: history)
        return TransferOutcomePresentation.make(
            state: operationState,
            rows: record.results,
            destinations: record.resultDestinationURLs,
            hasErrors: issueCount > 0,
            hasCriticalErrors: state == .failed,
            errorCount: issueCount,
            warningCount: 0,
            duration: duration,
            copyDurationSeconds: record.copyDurationSeconds,
            verifyDurationSeconds: record.verifyDurationSeconds,
            sourceFileCount: uniqueFiles.count,
            sourceBytes: sourceBytes,
            verificationMode: record.verificationMode,
            canRetry: TransferLibraryPresentation.actions(for: record, history: history).retry
                || record.projectRetry(in: history) != nil,
            canExport: true,
            sourceName: record.title,
            completionReason: displayedReason,
            independentDestinationCount: record.independentDestinationCount,
            selectedFileVerificationQualified: TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history),
            folderOnly: CardFolderScope.isSubfolder(record),
            priorSourceFault: !lineage.faults.isEmpty,
            lineageIncomplete: lineage.preventsSafeToEraseClaim && lineage.faults.isEmpty,
            mediaConcern: concern
        )
    }

    private static func cause(for record: LocalTransferRecord, state: CardSafetyState, history: [LocalTransferRecord]) -> String? {
        guard state == .needsAttention || state == .failed || state == .interrupted else { return nil }
        let reason = stopReason(for: record, state: state, history: history)
        // The row has no Retry then, so it says where to go instead.
        guard TransferLibraryPresentation.isBlockedByPartialFile(record) else { return reason }
        return TransferLibraryPresentation.adding(TransferLibraryPresentation.partialFileNotice, to: reason)
    }

    private static func stopReason(for record: LocalTransferRecord, state: CardSafetyState, history: [LocalTransferRecord]) -> String? {
        if state == .needsAttention {
            if record.state == .completed,
               let concern = TransferLibraryPresentation.recordingReviewMessage(for: record, in: history) {
                return concern
            }
            // Downgraded by another attempt, not by this one's rows.
            if TransferLibraryPresentation.safetyStateIgnoringLineage(for: record) == .safeToErase {
                let assessment = SourceFaultLineage.assess(for: record, in: history)
                if !assessment.faults.isEmpty {
                    return "Another attempt could not read this card reliably · Keep the card"
                }
                if assessment.preventsSafeToEraseClaim {
                    return "The record of other attempts is incomplete · Keep the card"
                }
            }
            if record.results.contains(where: { !$0.isSuccessStatus && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue }) {
                return "The card changed or could not be read consistently · Review all backups"
            }
            if record.results.contains(where: { !$0.isSuccessStatus && $0.failureReason == ResultFailureReason.sourceReadFailed.rawValue }) {
                return "The card could not be read · Review all backups"
            }
            // A partial file never replaces the drive and its reason below.
            if let warning = TransferLibraryPresentation.actions(for: record).folderConflict,
               warning != TransferLibraryPresentation.partialFileNotice { return warning }
            let issues = DestinationResultSummary.make(
                rows: record.results,
                destinations: record.resultDestinationURLs
            ).filter { $0.issueCount > 0 }
            if issues.count == 1, let issue = issues.first {
                let count = issue.issueCount
                let files = count == 1 ? "1 file failed" : "\(count) files failed"
                let drive = issue.issueTitle ?? issue.title
                if let reason = issue.sharedFailureReason { return "\(reason.backupLead(drive)) · \(files)" }
                return "\(files) on \(drive)"
            }
        }
        let summary = TransferOutcomePresentation.recordedCompletionReason(for: record)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty ? nil : summary
    }

    static func destinationSummary(_ names: [String]) -> String {
        guard let first = names.first else { return "No destinations" }
        let allOnOneDrive = names.allSatisfy {
            $0.compare(first, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        if allOnOneDrive {
            return names.count == 1 ? "1 destination on \(first)" : "\(names.count) destinations on \(first)"
        }
        return "\(names.count) destinations: \(names.joined(separator: ", "))"
    }

    /// Engine wording to plain language for the queue meta line; first clause only.
    static func plainCause(_ cause: String) -> String {
        var text = deduplicatedCause(cause)
        let replacements = [
            ("Original selected-file plan was not saved", "can't confirm every file was copied"),
            ("selected-file plan was not saved", "can't confirm every file was copied"),
            ("whole-card coverage cannot be confirmed", "can't confirm every file was copied"),
            ("Keep the source.", ""),
        ]
        for (from, to) in replacements {
            text = text.replacingOccurrences(of: from, with: to, options: .caseInsensitive)
        }
        // Whole words only: drive and file names may contain "source" or "destination".
        text = text.replacingOccurrences(
            of: #"\bdestination(s?)\b"#, with: "backup$1", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(
            of: #"\bsource\b"#, with: "card", options: [.regularExpression, .caseInsensitive])
        let first = text.split(separator: ";", omittingEmptySubsequences: true).first.map(String.init) ?? text
        var result = first.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix(".") { result.removeLast() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func deduplicatedCause(_ cause: String) -> String {
        var seen: Set<String> = []
        let clauses = cause.split(separator: ";", omittingEmptySubsequences: true).compactMap { clause -> String? in
            let value = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let key = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(key).inserted else { return nil }
            return value
        }
        return clauses.joined(separator: "; ")
    }
}

extension CardSafetyState {
    var isActiveQueueState: Bool {
        switch self {
        case .preparing, .copying, .verifying, .finishing: true
        default: false
        }
    }
}

enum QueueCommandPolicy {
    static func needsReview(_ record: LocalTransferRecord, in records: [LocalTransferRecord]) -> Bool {
        let safety = TransferLibraryPresentation.safetyState(for: record, in: records)
        return (safety == .needsAttention || safety == .failed || safety == .interrupted)
            && !TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: records)
    }

    static func canRunQueue(isPausedOnProblem: Bool, waitingCount: Int) -> Bool {
        !isPausedOnProblem && waitingCount > 0
    }

    /// A card the queue paused at hides Resume only until it is reviewed,
    /// which is the same rule `startQueue` applies.
    static func showsResume(
        hasSessionStarted: Bool, waitingCount: Int, pausedRecordID: UUID? = nil, reviewedIDs: Set<UUID> = []
    ) -> Bool {
        hasSessionStarted && waitingCount > 0 && isPauseAnswered(pausedRecordID, reviewedIDs: reviewedIDs)
    }

    /// Why a stopped queue is not running, or why Resume queue did nothing.
    /// The paused card's row already gives that card's own problem.
    static func stopReason(
        message: String?, queueIsRunning: Bool, waitingCount: Int,
        pausedRecordID: UUID? = nil, pausedSummary: String? = nil, reviewedIDs: Set<UUID> = []
    ) -> String? {
        guard !queueIsRunning, waitingCount > 0, isPauseAnswered(pausedRecordID, reviewedIDs: reviewedIDs),
              let message, !message.isEmpty else { return nil }
        return pausedRecordID != nil && message == pausedSummary ? nil : message
    }

    private static func isPauseAnswered(_ pausedRecordID: UUID?, reviewedIDs: Set<UUID>) -> Bool {
        pausedRecordID.map(reviewedIDs.contains) ?? true
    }
}

/// Eject is a safety capability, not merely a row action. Keep this check at
/// every UI and automatic-action boundary so an inconsistent presentation
/// fails closed instead of making a non-safe card look removable.
enum QueueEjectPolicy {
    static func canOfferEject(row: QueueSessionRow, platformSupportsEject: Bool) -> Bool {
        platformSupportsEject
            && row.action == .eject
            && row.safetyState == .safeToErase
    }

    static func shouldAutoEject(
        row: QueueSessionRow,
        platformSupportsEject: Bool,
        preferenceEnabled: Bool
    ) -> Bool {
        preferenceEnabled && canOfferEject(
            row: row,
            platformSupportsEject: platformSupportsEject
        )
    }
}

/// Eject failures by card. A new try clears only that card's failure, so one
/// card's success never hides another card's problem.
struct QueueEjectFailures: Equatable {
    private var messages: [UUID: String] = [:]
    /// The card's volume, kept only if it was listed when Eject was pressed.
    private var volumeIDs: [UUID: String] = [:]
    private(set) var connectedVolumeIDs: Set<String> = []

    mutating func begin(_ id: UUID, volumeID: String? = nil) {
        messages[id] = nil
        volumeIDs[id] = volumeID.flatMap { connectedVolumeIDs.contains($0) ? $0 : nil }
    }

    mutating func record(_ message: String, for id: UUID) {
        guard !hasLeft(id) else { return }
        messages[id] = message
    }

    /// A card ejected in Finder or pulled out has nothing left to eject. One
    /// that is still connected keeps its message, whatever its row now offers.
    mutating func updateConnectedVolumes(_ ids: Set<String>) {
        connectedVolumeIDs = ids
        for id in Array(messages.keys) where hasLeft(id) { messages[id] = nil }
    }

    private func hasLeft(_ id: UUID) -> Bool {
        volumeIDs[id].map { !connectedVolumeIDs.contains($0) } ?? false
    }

    /// Names each card. A card that has left the queue or was ejected since
    /// has nothing left to report.
    func lines(in rows: [QueueSessionRow]) -> [String] {
        rows.compactMap { row in
            guard row.action != .ejected, row.action != .removed, let message = messages[row.id] else { return nil }
            return "\(row.cardName): \(message)"
        }
    }
}

enum QueueRunningNoticePolicy {
    static func sectionNote(
        isRunning: Bool,
        isMobile: Bool,
        progress: TransferProgressPresentation,
        showsExpandedRunningProgress: Bool = false
    ) -> ProgressDeviceNote? {
        guard isRunning, isMobile, !showsExpandedRunningProgress else { return nil }
        return progress.deviceNotes.first { $0.text == TransferProgressPresentation.iOSBackgroundLimit }
    }
}

enum QueueHeroPolicy {
    static func shouldExpand(
        row: QueueSessionRow,
        previousRows: [QueueSessionRow],
        currentRows: [QueueSessionRow]
    ) -> Bool {
        shouldExpand(
            row: row,
            wasSafe: previousRows.first(where: { $0.id == row.id })?.showsSafeHero == true,
            otherCardIsRunning: currentRows.contains { $0.id != row.id && $0.isRunning }
        )
    }

    static func shouldExpand(row: QueueSessionRow, wasSafe: Bool, otherCardIsRunning: Bool) -> Bool {
        row.showsSafeHero && !wasSafe && !otherCardIsRunning
    }
}

enum ActiveQueuePresentation {
    static func canAddCard(isOperationInProgress: Bool, queueIsRunning: Bool, destinationCount: Int) -> Bool {
        (isOperationInProgress || queueIsRunning) && destinationCount > 0
    }

    static func showsReconnect(for state: LocalTransferState) -> Bool {
        state == .queued
    }
}

enum AutoQueuePolicy {
    static func candidates(
        eligibleRows: [ConnectedDrivesPresentation.Row],
        seenVolumeIDs: Set<String>,
        activeDestinationVolumeIDs: Set<String>
    ) -> [ConnectedDrivesPresentation.Row] {
        var claimedVolumeIDs = seenVolumeIDs
        return eligibleRows.filter {
            guard $0.role == .card, let volumeID = $0.volumeID,
                  !activeDestinationVolumeIDs.contains(volumeID),
                  claimedVolumeIDs.insert(volumeID).inserted else { return false }
            return true
        }
    }
}

enum QueueDockBadgePolicy {
    static func unresolvedCount(rows: [QueueSessionRow], reviewedIDs: Set<UUID>) -> Int {
        unresolvedIDs(rows: rows, reviewedIDs: reviewedIDs).count
    }

    private static func unresolvedIDs(rows: [QueueSessionRow], reviewedIDs: Set<UUID>) -> Set<UUID> {
        // Queue construction already folds superseded attempts by source identity.
        // A visible warning stays unresolved until reviewed, even if another
        // verified transfer has the same card name.
        Set(rows.compactMap { row in
            guard !row.isNeutralResult, !reviewedIDs.contains(row.id) else { return nil }
            switch row.safetyState {
            case .needsAttention, .failed, .interrupted: return row.id
            default: return nil
            }
        })
    }

    static func totalUnresolvedCount(
        rows: [QueueSessionRow], reviewedIDs: Set<UUID>, standaloneAttentionIDs: Set<UUID>
    ) -> Int {
        unresolvedIDs(rows: rows, reviewedIDs: reviewedIDs).union(standaloneAttentionIDs).count
    }

    /// The Dock badge shows the unresolved count, or nothing when clean.
    static func badgeLabel(forCount count: Int) -> String? {
        count == 0 ? nil : String(count)
    }
}


/// One formatter per calendar and locale: rows rebuild their meta line often.
/// The "jmm" template gives each user's 12 or 24 hour clock.
private final class TimeFormatterCache: @unchecked Sendable {
    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]

    func string(from date: Date, calendar: Calendar) -> String {
        let locale = calendar.locale ?? .current
        let key = "\(calendar.identifier)|\(calendar.timeZone.identifier)|\(locale.identifier)"
        lock.lock(); defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = formatters[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate("jmm")
            formatters[key] = formatter
        }
        // Newer ICU puts a narrow no-break space before AM/PM; a plain space wraps and reads the same.
        return formatter.string(from: date).replacingOccurrences(of: "\u{202F}", with: " ")
    }
}

/// A projection of one session, separate from journal and execution order.
/// Keep the active row and the next waiting card near the setup area, and
/// leave a real landing place for the last card even in a long queue.
struct TransferQueueDisplay {
    let visible: [QueueSessionRow]
    let waiting: [QueueSessionRow]
    let middleCount: Int
    let olderCount: Int

    init(rows: [QueueSessionRow], pausedID: UUID?, expanded: Bool = false,
         showsOlder: Bool = false, keepVisible: Set<UUID> = []) {
        var active: [QueueSessionRow] = []
        var pending: [QueueSessionRow] = []
        var review: [QueueSessionRow] = []
        var receipts: [QueueSessionRow] = []
        for row in rows {
            if row.isRunning || row.id == pausedID {
                active.append(row)
            } else if row.isEditable {
                pending.append(row)
            } else if row.action == .review {
                review.append(row)
            } else {
                receipts.append(row)
            }
        }
        // Legacy receipts without dates retain reverse session order.
        let recent = receipts.reversed().sorted { ($0.endedAt ?? .distantPast) > ($1.endedAt ?? .distantPast) }
        let earlier = recent.dropFirst().filter { !keepVisible.contains($0.id) && $0.action != .ejecting }
        olderCount = earlier.count
        waiting = pending
        // A newly appended card can turn the focused tail into a middle row.
        // Never remove the user's editing or keyboard target from the layout.
        let protectedMiddle = pending.dropFirst().dropLast().contains { keepVisible.contains($0.id) }
        middleCount = pending.count > 3 && !protectedMiddle ? pending.count - 2 : 0
        var result = active
        if !expanded, middleCount > 0 {
            result.append(pending[0])
            result.append(pending[pending.count - 1])
        } else {
            result += pending
        }
        result += review.reversed()
        if showsOlder || olderCount == 0 {
            result += recent
        } else {
            result += recent.prefix(1)
            result += recent.dropFirst().filter { keepVisible.contains($0.id) || $0.action == .ejecting }
        }
        visible = result
    }
}
