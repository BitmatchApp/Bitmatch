import Foundation
import BitMatchEngine

/// A saved path can disprove whole-card coverage even after the card has
/// gone away. Never consult the disk currently occupying an old mount path.
/// A negative answer does not establish identity or authorize a handoff.
enum CardFolderScope {
    static let guidance = "Only the selected folder was checked. Do not erase the card."

    static func isSubfolder(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.pathComponents
        if path.starts(with: ["/", "Volumes"]) { return path.count > 3 }
        let mobile = path.starts(with: ["/", "private"]) ? path.dropFirst(2) : path.dropFirst()
        if mobile.starts(with: ["var", "mobile", "Library", "LiveFiles"]) {
            // LiveFiles/<provider>/<volume>/<selected folder>
            return mobile.count > 6
        }
        return false
    }

    static func isSubfolder(_ record: LocalTransferRecord) -> Bool {
        isSubfolder(record.source.url) || record.runSourceURL.map(isSubfolder) == true
    }
}

/// Keep older Quick rows' original status in the journal, but present their
/// successful copy as unverified everywhere a person reads it.
enum TransferHistoryResultPresentation {
    /// The rows History's details show, at most `limit`: failures first,
    /// then unverified, verified, and last excluded and skipped ones, each in
    /// saved order. A failure must not hide behind a full list of good files.
    static func previewRows(_ rows: [ResultRow], limit: Int) -> [ResultRow] {
        let limit = max(0, limit)
        guard limit > 0 else { return [] }
        enum Kind { case failed, copied, omitted }
        // A card has thousands of rows but only a few different statuses.
        var kinds: [String: Kind] = [:]
        var failed: [ResultRow] = [], unverified: [ResultRow] = []
        var verified: [ResultRow] = [], omitted: [ResultRow] = []
        for row in rows {
            let kind: Kind
            if let known = kinds[row.status] {
                kind = known
            } else {
                kind = row.isOmittedBySelection ? .omitted : row.isSuccessStatus ? .copied : .failed
                kinds[row.status] = kind
            }
            switch kind {
            case .failed:
                failed.append(row)
                if failed.count == limit { return failed }
            case .copied:
                guard unverified.count < limit else { continue }
                if !row.hasVerifiedCopyEvidence {
                    unverified.append(row)
                } else if verified.count < limit {
                    verified.append(row)
                }
            case .omitted:
                if omitted.count < limit { omitted.append(row) }
            }
        }
        return Array((failed + unverified + verified + omitted).prefix(limit))
    }

    static func statusText(for row: ResultRow, mode: VerificationMode) -> String {
        if mode == .quick && row.isSuccessStatus {
            return "Copied · contents not verified"
        }
        if row.isVerifiedStatus && !row.hasVerifiedCopyEvidence {
            return "Verification cannot be confirmed"
        }
        if row.recopyOutcome == "recovered" {
            return row.status + " · recovered after one re-copy (first copy failed verification)"
        }
        let reasonNote = row.failureDetail.map { " · " + $0 } ?? row.failureReason
            .flatMap(ResultFailureReason.init(rawValue:))
            .map { " · " + $0.rowNote } ?? ""
        let recopy = row.recopyOutcome == "stillFailed" ? " · re-copy also failed" : ""
        guard let note = row.markingNote else { return row.status + recopy + reasonNote }
        return row.status + " · " + note + recopy + reasonNote
    }
}

/// What History shows for each journal record, and which records raise the
/// "review in History" banner on Mac, iPad and iPhone.
/// Pure values, so every platform shows the same state the same way.
enum TransferLibraryPresentation {

    struct SearchMatch: Identifiable, Sendable {
        let record: LocalTransferRecord
        let clipLine: String?

        var id: UUID { record.id }
    }

    /// Derived clip text and destination states. The History model builds this
    /// only for a nonempty search and reuses it within that journal snapshot.
    struct SearchIndex: Sendable {
        private enum BuildError: Error { case duplicateRecordID }

        private enum DestinationState: Int, Sendable {
            case verified
            case skipped
            case notVerified
            case excluded
            case failed

            init(_ row: ResultRow, mode: VerificationMode) {
                if ResultOutcome(statusText: row.status) == .excludedAppleDouble { self = .excluded }
                else if row.isSkippedFinderMetadata { self = .skipped }
                else if !row.isSuccessStatus { self = .failed }
                else if mode == .quick { self = .notVerified }
                else if row.hasVerifiedCopyEvidence { self = .verified }
                else { self = .notVerified }
            }
        }

        private struct Clip: Sendable {
            let name: String
            let lowercaseName: String
            let lowercaseRelativePath: String
            var destinationStates: [String: DestinationState]
            var destinationOrder: [String]
        }

        private let clipsByRecordID: [UUID: [Clip]]

        init(records: [LocalTransferRecord]) {
            clipsByRecordID = Self.buildClips(records: records, checkCancellation: {}, onRowVisited: nil)
        }

        /// The History worker never publishes a partial index. The optional
        /// checkpoint lets tests suspend inside the real loop without sleeps.
        static func cancellable(
            records: [LocalTransferRecord],
            onRowVisited: (@Sendable () -> Void)? = nil
        ) throws -> SearchIndex {
            var recordIDs: Set<UUID> = []
            for record in records {
                try Task.checkCancellation()
                guard recordIDs.insert(record.id).inserted else {
                    // A malformed journal must not attach one attempt's clip
                    // text to another attempt sharing its identifier.
                    throw BuildError.duplicateRecordID
                }
            }
            let clips = try buildClips(
                records: records,
                checkCancellation: { try Task.checkCancellation() },
                onRowVisited: onRowVisited
            )
            return SearchIndex(clipsByRecordID: clips)
        }

        private init(clipsByRecordID: [UUID: [Clip]]) {
            self.clipsByRecordID = clipsByRecordID
        }

        private static func buildClips(
            records: [LocalTransferRecord],
            checkCancellation: () throws -> Void,
            onRowVisited: (@Sendable () -> Void)?
        ) rethrows -> [UUID: [Clip]] {
            try checkCancellation()
            var indexed: [UUID: [Clip]] = [:]
            for record in records {
                try checkCancellation()
                let destinationNames = DestinationIdentityPresentation.nameMap(
                    for: record.resultDestinationURLs
                )
                // Rows describe the card as it was during this attempt. A reconnect
                // can move the bookmark, and two folders can contain the same clip name.
                let source = ResultPathMatch.comparablePath((record.runSourceURL ?? record.source.url).path)
                var positions: [Data: Int] = [:]
                var clips: [Clip] = []

                for row in record.results {
                    try checkCancellation()
                    onRowVisited?()
                    // Fold case only for the query. Files on a case-sensitive volume
                    // can differ in case or Unicode spelling yet have separate outcomes.
                    let absolute = row.path.utf8.first == 0x2F
                    let path = absolute ? ResultPathMatch.comparablePath(row.path) : row.path
                    let relative = absolute ? ResultPathMatch.relativePath(path, under: source) : path
                    // Older rows may already be relative. Unmatched absolute paths
                    // still distinguish clips, but only their filenames are searchable.
                    let key = Data((relative ?? path).utf8)
                    let position: Int
                    if let existing = positions[key] {
                        position = existing
                    } else {
                        let name = row.fileName
                        position = clips.count
                        positions[key] = position
                        clips.append(Clip(
                            name: name,
                            lowercaseName: name.lowercased(),
                            lowercaseRelativePath: (relative ?? name).lowercased(),
                            destinationStates: [:],
                            destinationOrder: []
                        ))
                    }
                    let destination = DestinationIdentityPresentation.resultDriveName(
                        for: row,
                        destinationNames: destinationNames
                    ) ?? "Destination"
                    let state = DestinationState(row, mode: record.verificationMode)
                    if let previous = clips[position].destinationStates[destination] {
                        if previous.rawValue >= state.rawValue { continue }
                    } else {
                        clips[position].destinationOrder.append(destination)
                    }
                    clips[position].destinationStates[destination] = state
                }
                indexed[record.id] = clips
            }
            try checkCancellation()
            return indexed
        }

        func match(for record: LocalTransferRecord, search: String) -> SearchMatch? {
            match(for: record, search: search, checkCancellation: {}, onClipVisited: nil)
        }

        func cancellableMatch(
            for record: LocalTransferRecord,
            search: String,
            onClipVisited: (@Sendable () -> Void)? = nil
        ) throws -> SearchMatch? {
            try match(
                for: record, search: search,
                checkCancellation: { try Task.checkCancellation() },
                onClipVisited: onClipVisited
            )
        }

        private func match(
            for record: LocalTransferRecord,
            search: String,
            checkCancellation: () throws -> Void,
            onClipVisited: (@Sendable () -> Void)?
        ) rethrows -> SearchMatch? {
            try checkCancellation()
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !query.isEmpty else { return SearchMatch(record: record, clipLine: nil) }
            if TransferLibraryPresentation.matchesMetadata(
                lowercaseQuery: query,
                title: record.title,
                summary: record.summary,
                projectName: record.reportSettings.projectName,
                backupNames: record.destinations.map { $0.url.lastPathComponent }
            ) {
                return SearchMatch(record: record, clipLine: nil)
            }

            var first: Clip?
            var count = 0
            for clip in clipsByRecordID[record.id] ?? [] {
                try checkCancellation()
                onClipVisited?()
                if clip.lowercaseName.contains(query) || clip.lowercaseRelativePath.contains(query) {
                    if first == nil { first = clip }
                    count += 1
                }
            }
            try checkCancellation()
            guard let first else { return nil }
            let destinations = first.destinationOrder.map { destination in
                switch first.destinationStates[destination] ?? .failed {
                case .verified: destination
                case .skipped: "\(destination) (skipped Finder view file)"
                case .notVerified: "\(destination) (not verified)"
                case .failed: "\(destination) (failed)"
                case .excluded: "\(destination) (intentionally excluded)"
                }
            }
            let destinationText = Self.naturalList(destinations)
            let firstLine = destinationText.isEmpty ? first.name : "\(first.name) on \(destinationText)"
            let remaining = count - 1
            let line: String
            if remaining == 1 { line = "\(firstLine) and 1 more clip" }
            else if remaining > 1 { line = "\(firstLine) and \(remaining) more clips" }
            else { line = firstLine }
            return SearchMatch(record: record, clipLine: line)
        }

        private static func naturalList(_ values: [String]) -> String {
            switch values.count {
            case 0: ""
            case 1: values[0]
            case 2: "\(values[0]) and \(values[1])"
            default: "\(values.dropLast().joined(separator: ", ")), and \(values.last!)"
            }
        }
    }

    struct AttentionNotice: Equatable, Sendable {
        let recordID: UUID
        let title: String
        let detail: String
        let systemImage: String
        let tint: CardSafetyTint
        /// Collapsed History rows never repeat the finish-screen erase
        /// guidance; the pill already carries words, symbol and color.
        let rowDetail: String?
    }

    /// A record's state as a word, a symbol and a tint. Color is never the
    /// only signal, and green belongs only to checksum-verified completion.
    struct StateLabel: Equatable, Sendable {
        let title: String
        let accessibilityLabel: String
        let systemImage: String
        let tint: CardSafetyTint
        /// Collapsed History rows never repeat the finish-screen erase
        /// guidance; the pill already carries words, symbol and color.
        let rowDetail: String?
        // History is a receipt. Even a fully proven record can't vouch
        // for a card that has been reused since this attempt.
        let historicalTitle: String?
        var historyTitle: String { historicalTitle ?? title }
        var historyAccessibilityLabel: String { historicalTitle ?? accessibilityLabel }
    }

    /// What this record alone says. Private on purpose: a verified retry
    /// can look safe here while an earlier attempt could not read the card,
    /// so every verdict surface goes through the history-aware form.
    private static func recordedSafetyState(for record: LocalTransferRecord) -> CardSafetyState {
        switch record.state {
        case .queued: return .waiting
        case .running: return .copying(progress: nil)
        case .completed, .issues:
            guard record.sourceMediaConcern == nil, !record.results.isEmpty else { return .needsAttention }
            if record.verificationMode == .quick {
                // Quick journals are always `.issues`: that state alone does
                // not distinguish a clean size-only copy from a failed report.
                // Older records have no explicit verdict, so keep them out of
                // the benign copied-only state rather than hide a real issue.
                guard record.quickOnlyUnverified == true else { return .needsAttention }
                // `quickOnlyUnverified` is the verdict's copied-not-verified
                // answer, which already required any skips to be proven.
                if record.results.contains(where: { ResultOutcome(statusText: $0.status) == .copiedUnverified }),
                   TransferJournal.finderMetadataSkipsProven(record),
                   hasCompleteEvidence(record, where: {
                    ResultOutcome(statusText: $0.status) == .copiedUnverified || $0.isSkippedFinderMetadata
                }) {
                    return .copiedNotVerified
                }
                // Quick never verifies file contents, even if a malformed or
                // legacy record carries rows that claim otherwise.
                return .needsAttention
            }
            // The journal sets `.completed` only when the record's skipped
            // Finder view files are proven, so a skipped row stands in for
            // a copy here; an unproven skip leaves the record `.issues`. The
            // same rule is asked again so a hand-edited or older `.completed`
            // record cannot vouch for its own skipped rows.
            if record.state == .completed, TransferCompletion.verifiedEvidenceAgrees(record.results),
               TransferJournal.finderMetadataSkipsProven(record),
               hasCompleteEvidence(record, where: { $0.isVerifiedStatus || $0.isSkippedFinderMetadata }) {
                return .safeToErase
            }
            return .needsAttention
        case .failed: return .failed
        case .interrupted, .cancelled: return .interrupted
        }
    }

    /// Whole-history form: a verified retry keeps an earlier attempt's
    /// source-fault warning, so an otherwise safe verdict is downgraded.
    /// Callers with only one record cannot see lineage and must not claim
    /// this check was done.
    /// Deliberately lineage-blind: what this one record's own evidence says.
    /// For callers that apply the lineage downgrade themselves (notification
    /// kind, the finish screen's own wording). Never a verdict on its own.
    static func safetyStateIgnoringLineage(for record: LocalTransferRecord) -> CardSafetyState {
        recordedSafetyState(for: record)
    }

    static func safetyState(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> CardSafetyState {
        let base = recordedSafetyState(for: record)
        guard base == .safeToErase else { return base }
        guard CardFolderScope.isSubfolder(record)
                || SourceFaultLineage.assess(for: record, in: records).preventsSafeToEraseClaim else { return base }
        return .needsAttention
    }

    static func stateLabel(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> StateLabel {
        stateLabel(for: record, in: records, hasVerifiedSelectedFiles: TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: records))
    }

    private static func stateLabel(for record: LocalTransferRecord, in records: [LocalTransferRecord], hasVerifiedSelectedFiles: Bool) -> StateLabel {
        if hasVerifiedSelectedFiles {
            return StateLabel(title: "Selected files verified", accessibilityLabel: "Selected files verified",
                systemImage: "checkmark.circle", tint: .gray, rowDetail: nil, historicalTitle: nil)
        }
        return stateLabel(safetyState(for: record, in: records))
    }

    /// A collapsed row's label and detail line from one evidence scan set.
    /// `hasVerifiedSelectedFiles` decides both, so computing them separately
    /// scanned every result row twice per row per body pass.
    struct RowPresentation: Equatable, Sendable {
        let stateLabel: StateLabel
        let detailLine: String
        let destinationNames: String?
    }

    /// `cardChanged`: BitMatch later found the card or a backup changed.
    static func rowPresentation(for record: LocalTransferRecord, in records: [LocalTransferRecord],
                                cardChanged: Bool = false) -> RowPresentation {
        let verified = TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: records)
        let saved = stateLabel(for: record, in: records, hasVerifiedSelectedFiles: verified)
        return RowPresentation(
            // Only a verified card has a historical title to take back.
            stateLabel: cardChanged && saved.historicalTitle != nil ? changedLabel : saved,
            detailLine: detailLine(
                destinationCount: record.destinations.count,
                fileCount: fileCount(for: record)
            ),
            destinationNames: destinationNames(record.destinations.map {
                $0.displayName ?? DestinationIdentityPresentation.title(for: $0.url)
            })
        )
    }

    /// These are recorded targets, never a claim about what was written or
    /// which volumes are currently mounted. Keep the destination count too.
    static func destinationNames(_ names: [String]) -> String? {
        let labels = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !labels.isEmpty, !labels.contains("") else { return nil }
        var seen = Set<String>()
        let distinct = labels.filter { seen.insert($0).inserted }
        let shown = distinct.prefix(3).joined(separator: " + ")
        return distinct.count > 3 ? "\(shown) + …" : shown
    }

    private static let changedLabel = StateLabel(
        title: "Keep the card", accessibilityLabel: "Keep the card",
        systemImage: CardSafetyState.needsAttention.symbol, tint: CardSafetyState.needsAttention.tint,
        rowDetail: nil, historicalTitle: nil)

    private static func stateLabel(_ safetyState: CardSafetyState) -> StateLabel {
        let accessibilityLabel = safetyState == .copiedNotVerified
            ? "Copied, not verified: size check only"
            : safetyState.title
        return StateLabel(
            title: safetyState.title,
            accessibilityLabel: accessibilityLabel,
            systemImage: safetyState.symbol,
            tint: safetyState.tint,
            rowDetail: nil,
            historicalTitle: safetyState == .safeToErase ? "Verified at transfer" : nil
        )
    }

    /// A recording warning can coexist with an unreliable source read.
    /// Keep both facts visible on a later completed attempt.
    static func recordingReviewMessage(for record: LocalTransferRecord, in records: [LocalTransferRecord]) -> String? {
        guard let concern = SourceFaultLineage.mediaConcern(for: record, in: records) else { return nil }
        if record.state == .completed, !SourceFaultLineage.assess(for: record, in: records).faults.isEmpty {
            return "Another attempt could not read this card reliably. " + concern
        }
        return concern
    }

    /// Older successful summaries can outlive their proof. Keep operational
    /// failure details, but never repeat a completed attempt's original
    /// success message when an earlier source fault or incomplete plan wins.
    static func historyMessage(for record: LocalTransferRecord, in records: [LocalTransferRecord],
                               safety: CardSafetyState, cardChanged: Bool = false) -> String {
        let concern = recordingReviewMessage(for: record, in: records)
        if record.state == .completed {
            if let concern { return concern }
            if cardChanged { return ReportSummary.LaterCopy.changedGuidance }
            if safety == .safeToErase {
                let folders = record.destinations.map {
                    $0.displayName ?? DestinationIdentityPresentation.title(for: $0.url)
                }
                return "Backed up to \(folders.formatted(.list(type: .and)))."
            }
            if TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: records) {
                return "Only the selected files were verified. Keep the card."
            }
            return "The saved evidence can’t confirm a complete backup."
        }
        let summary = record.summary.components(separatedBy: " Reports on an unavailable backup").first ?? record.summary
        if let concern, !summary.contains(concern) { return summary + " " + concern }
        return summary
    }

    private static func hasCompleteEvidence(
        _ record: LocalTransferRecord,
        where accepts: (ResultRow) -> Bool
    ) -> Bool {
        record.results.allSatisfy(accepts) && TransferJournal.hasCompletePlannedResults(record)
    }

    /// Nil distinguishes older records with no saved plan from incomplete results.
    static func savedResultsCoverSelectedPlan(_ record: LocalTransferRecord) -> Bool? {
        guard record.plannedFileCounts != nil else { return nil }
        return TransferJournal.hasCompletePlannedResults(record)
    }

    /// The buttons a record offers. Mirrors the journal's own rules
    /// (`LocalTransferState.canRetry`, project cards retried from their project).
    struct Actions: Equatable, Sendable {
        var removeFromQueue = false
        var reconnect = false
        var retry = false
        var retryWithoutASCMHL = false
        var folderConflict: String?
        var export = false
        /// Project cards are reviewed and retried in their project, not here.
        var showsProjectReviewNote = false
    }

    static func actions(state: LocalTransferState, isProjectCard: Bool, generateASCMHL: Bool) -> Actions {
        var actions = Actions()
        let canRetry = state.canRetry && !isProjectCard
        if state == .queued {
            actions.removeFromQueue = true
            actions.reconnect = !isProjectCard
        } else if canRetry {
            actions.retry = true
            actions.reconnect = true
            actions.retryWithoutASCMHL = generateASCMHL
        }
        actions.export = state != .queued && state != .running
        actions.showsProjectReviewNote = isProjectCard && state != .completed
        return actions
    }

    static let partialFileNotice = "A partly copied file may still be in the original folder. Choose Review recovery in History."
    /// A paired device lists History but cannot open the recovery review.
    static let remotePartialFileNotice = "A partly copied file may still be in the original folder. Keep the card and choose Review recovery in History on the Mac."

    /// Only a partial file blocks Retry; no saved row names a conflict.
    static func isBlockedByPartialFile(_ record: LocalTransferRecord) -> Bool {
        actions(for: record).folderConflict == partialFileNotice
    }

    /// The notice never says why the attempt stopped, so it follows the reason.
    static func adding(_ notice: String, to reason: String?) -> String {
        guard let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), let last = reason.last else { return notice }
        return reason + (".!?".contains(last) ? " " : ". ") + notice
    }

    /// Why retrying in the original folders would run into a file there. A
    /// stopped attempt can have no rows and still have left a partial file.
    private static func retryConflict(for record: LocalTransferRecord) -> String? {
        if let conflict = TransferRecoverySummary.folderConflict(in: record.results) { return conflict }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        if record.partialMayHoldClipName { return partialFileNotice }
        #endif
        return nil
    }

    /// Recovery is a retry, so it inherits what earlier attempts say about
    /// the card. Asks the same rule that will judge it. Nil when a verified
    /// recovery could still clear the card.
    static func recoveryKeepsCardNotice(for record: LocalTransferRecord, in history: [LocalTransferRecord]) -> String? {
        let recovery = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: record.source, destinations: record.destinations,
            verificationMode: record.verificationMode, cameraSettings: record.cameraSettings,
            reportSettings: record.reportSettings, retryOf: record.id)
        guard SourceFaultLineage.assess(for: recovery, in: history).preventsSafeToEraseClaim else { return nil }
        return "BitMatch can’t confirm that an earlier attempt read the card correctly, so it will still tell you to keep the card, even if every file verifies."
    }

    static func hasActiveRetry(_ id: UUID, in history: [LocalTransferRecord]) -> Bool {
        history.contains { $0.retryOf == id && $0.state.showsInQueue }
    }

    static func actions(for record: LocalTransferRecord, history: [LocalTransferRecord] = []) -> Actions {
        var available = actions(state: record.state, isProjectCard: record.projectID != nil, generateASCMHL: record.generateASCMHL)
        if available.retry, let conflict = retryConflict(for: record) {
            // The same output reservation would be reused, even without ASC MHL.
            // A deliberate recheck remains available through Reconnect.
            available.folderConflict = conflict
            available.retry = false
            available.retryWithoutASCMHL = false
        }
        if available.retry && hasActiveRetry(record.id, in: history) {
            available.retry = false
            available.retryWithoutASCMHL = false
        }
        return available
    }

    static func canConfirmIdentity(_ resource: LocalTransferResource) -> Bool {
        resource.volumeID != nil && resource.resourceID != nil
    }

    /// A successful folder check applies only to the attempt that was checked.
    /// The journal validates the bookmarks again before committing a retry.
    enum ReconnectAction { case none, checkAgain, alreadyQueued, reviewConflict, retry }

    static func reconnectAction(_ record: LocalTransferRecord, stale: [Int]?,
                                checkedRevision: UInt64?, history: [LocalTransferRecord]) -> ReconnectAction {
        guard let stale else { return .none }
        guard checkedRevision == (record.revision ?? 0) else { return .checkAgain }
        guard stale.isEmpty, record.canRetry, record.state != .queued else { return .none }
        if hasActiveRetry(record.id, in: history) {
            return .alreadyQueued
        }
        return actions(for: record).folderConflict == nil ? .retry : .reviewConflict
    }

    /// A saved bookmark only updates one location. Give the next step from the
    /// fresh check of the entire transfer, including the other backups.
    static func reconnectGuidance(for record: LocalTransferRecord, stale: [Int]?) -> String? {
        guard let stale else { return nil }
        if !stale.isEmpty {
            let resources = [record.source] + record.destinations
            if stale.contains(where: { !resources.indices.contains($0) || !canConfirmIdentity(resources[$0]) }) {
                return "BitMatch can’t confirm the original folder for every location. Reconnect the original drives and choose Check again. If a folder still can’t be confirmed, start a new transfer."
            }
            let remaining = stale.count == 1 ? "One folder still needs access." : "\(stale.count) folders still need access."
            return remaining + " Choose the original folder on each drive. Earlier attempts are kept."
        }
        let available = actions(for: record)
        if let conflict = available.folderConflict {
            if conflict == partialFileNotice {
                return "All folders are connected. A partly copied file may still be in the original folder. Recovering in new folders leaves it untouched."
            }
            return conflict + " Only retry in the original folders if you’ve resolved the conflict."
        }
        if available.retry {
            return "All folders are connected. Retry checks existing copies and keeps the previous attempt in History."
        }
        if record.state == .queued {
            return "All folders are connected. Return to the queue to continue."
        }
        return "All folders are connected."
    }

    /// Queue is active work only. Every finished attempt belongs in History.
    static func isVisible(state: LocalTransferState, showHistory: Bool) -> Bool {
        showHistory ? state != .queued && state != .running : state == .queued || state == .running
    }

    /// Case-insensitive match on the card, summary, project and backup folder names.
    static func matches(search: String, title: String, summary: String, projectName: String, backupNames: [String]) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        return matchesMetadata(lowercaseQuery: query, title: title, summary: summary,
                               projectName: projectName, backupNames: backupNames)
    }

    private static func matchesMetadata(lowercaseQuery query: String, title: String, summary: String,
                                        projectName: String, backupNames: [String]) -> Bool {
        return ([title, summary, projectName] + backupNames)
            .joined(separator: " ")
            .lowercased()
            .contains(query)
    }

    static func visibleMatches(
        _ records: [LocalTransferRecord],
        showHistory: Bool,
        search: String,
        index: SearchIndex
    ) -> [SearchMatch] {
        records.compactMap { record in
            guard isVisible(state: record.state, showHistory: showHistory) else { return nil }
            return index.match(for: record, search: search)
        }
    }

    static func cancellableVisibleMatches(
        _ records: [LocalTransferRecord],
        search: String,
        index: SearchIndex
    ) throws -> [SearchMatch] {
        var matches: [SearchMatch] = []
        for record in records {
            try Task.checkCancellation()
            guard isVisible(state: record.state, showHistory: true) else { continue }
            if let match = try index.cancellableMatch(for: record, search: search) {
                matches.append(match)
            }
        }
        try Task.checkCancellation()
        return matches
    }

    static func visibleRecords(_ records: [LocalTransferRecord], showHistory: Bool, search: String) -> [LocalTransferRecord] {
        visibleMatches(records, showHistory: showHistory, search: search, index: SearchIndex(records: records))
            .map(\.record)
    }

    static func reviewTargetRecordID(requested: UUID?, visibleRecords: [LocalTransferRecord]) -> UUID? {
        guard let requested, visibleRecords.contains(where: { $0.id == requested }) else { return nil }
        return requested
    }

    static func recent(_ records: [LocalTransferRecord], limit: Int) -> [LocalTransferRecord] {
        guard limit > 0 else { return [] }
        return Array(records
            .filter { $0.state != .queued && $0.state != .running }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(limit))
    }

    /// The counts shown on the Queue/History segmented control.
    static func tabCounts(_ records: [LocalTransferRecord]) -> (queue: Int, history: Int) {
        let queue = records.filter { $0.state == .queued || $0.state == .running }.count
        return (queue, records.count - queue)
    }

    /// The row's secondary line counts selected locations. Old records may
    /// have no storage identifiers, or multiple folders on a single drive.
    /// Files on the card, not result rows: each file has one row per
    /// destination, so two destinations showed "38 files" for a 19-file card.
    static func fileCount(for record: LocalTransferRecord) -> Int {
        // Both kinds of omission lie outside the selected plan.
        return Set(TransferJournal.plannedRows(record).map(\.path)).count
    }

    static func detailLine(destinationCount: Int, fileCount: Int) -> String {
        let locations = destinationCount == 1 ? "1 destination" : "\(destinationCount) destinations"
        guard fileCount > 0 else { return "\(locations) · No selected files recorded" }
        let files = fileCount == 1 ? "1 file" : "\(fileCount) files"
        return "\(locations) · \(files)"
    }

    // MARK: - Banner

    /// How many failed or interrupted transfers the banner on every platform
    /// asks the user to review. Every finished run remains in History.
    static func needsAttentionCount(states: [LocalTransferState]) -> Int {
        states.filter { $0 == .interrupted || $0 == .failed }.count
    }

    static func needsAttentionCount(_ records: [LocalTransferRecord]) -> Int {
        needsAttentionCount(states: records.map(\.state))
    }

    /// A problem already named by the Queue pause banner is not announced a
    /// second time above the screen. Other history problems still count.
    static func needsAttentionCount(_ records: [LocalTransferRecord], excluding suppressedIDs: Set<UUID>) -> Int {
        needsAttentionCount(records.filter { !suppressedIDs.contains($0.id) })
    }

    /// Banner text, or nil when there is nothing to review.
    static func bannerTitle(needsAttentionCount count: Int) -> String? {
        switch count {
        case ..<1: return nil
        case 1: return "Transfer needs attention — review in History"
        default: return "\(count) transfers need attention — review in History"
        }
    }

    /// The most recent interrupted or failed transfer shown beneath the toolbar.
    /// It takes precedence over the notification prompt until dismissed.
    static func attentionNotice(
        records: [LocalTransferRecord],
        isTransferRunning: Bool,
        dismissedIDs: Set<UUID>,
        suppressedIDs: Set<UUID> = []
    ) -> AttentionNotice? {
        guard !isTransferRunning else { return nil }
        guard let record = records
                .filter({
                    ($0.state == .interrupted || $0.state == .failed)
                        && !dismissedIDs.contains($0.id)
                        && !suppressedIDs.contains($0.id)
                })
                .max(by: { $0.createdAt < $1.createdAt }) else { return nil }
        return AttentionNotice(
            recordID: record.id,
            title: record.state == .interrupted
                ? "A previous transfer was interrupted."
                : "A previous transfer failed.",
            detail: "Do not erase the card.",
            systemImage: "exclamationmark.triangle.fill",
            tint: record.state == .failed ? .red : .amber,
            rowDetail: nil
        )
    }
}

extension VerificationScopeEvidence {
    /// Counts here describe stored evidence, including partial attempts.
    /// Only the history-aware verdict can speak for the whole card.
    var historyCounts: String {
        guard recordedSelectedResults > 0 else { return "No results were saved for the selected files." }
        let files = recordedSelectedSourceFiles == 1 ? "1 source file" : "\(recordedSelectedSourceFiles.formatted()) source files"
        if recordedSelectedResults == 1 {
            return recordedVerifiedResults == 1
                ? "\(files) · 1 saved result marked verified"
                : "\(files) · No verified result recorded"
        }
        return "\(files) · \(recordedVerifiedResults.formatted()) of \(recordedSelectedResults.formatted()) saved results marked verified"
    }

    /// A saved attempt's scope, with the Finder-file setting that applied to
    /// it: on when the run recorded a proven list (even an empty one), off
    /// when its settings say so, and unknown (nil) for an older record, which
    /// decodes the missing setting as on but never recorded a list.
    init(record: LocalTransferRecord) {
        let setting: Bool? = record.skippedFinderMetadataPaths != nil
            ? true : (record.cameraSettings.skipFinderViewFiles ? nil : false)
        self.init(selectedMode: record.verificationMode, results: record.results,
                  includeModePlan: record.plannedFileCounts != nil, skipFinderViewFiles: setting,
                  plannedRows: TransferJournal.plannedRows(record))
    }
}
