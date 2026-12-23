import Foundation
import BitMatchEngine

/// The action the outcome screen draws as its prominent button: the step
/// the user most likely takes next.
enum OutcomePrimaryAction: Equatable, Sendable {
    case newTransfer
    case retry
}

/// File results by how they ended. A row is one file on one backup.
struct OutcomeFileCounts: Equatable, Sendable {
    let verified: Int
    let copiedNotVerified: Int
    let needsAttention: Int

    var excluded: Int = 0
    /// Skipped Finder view files: not an issue and not an exclusion. The
    /// verdict, not this count, says whether the run's skips are proven.
    var skipped: Int = 0

    var total: Int { verified + copiedNotVerified + needsAttention + excluded + skipped }

    static func make(rows: [ResultRow], verificationMode: VerificationMode? = nil,
                     unconfirmed: Set<UUID> = []) -> Self {
        var verified = 0
        var copied = 0
        var attention = 0
        var excluded = 0
        var skipped = 0
        for row in rows {
            if ResultOutcome(statusText: row.status) == .excludedAppleDouble {
                excluded += 1
            } else if row.isSkippedFinderMetadata {
                skipped += 1
            } else if !row.isSuccessStatus {
                attention += 1
            } else if verificationMode != .quick && !unconfirmed.contains(row.id) && TransferOutcomePresentation.isVerified(row) {
                verified += 1
            } else {
                copied += 1
            }
        }
        return Self(verified: verified, copiedNotVerified: copied, needsAttention: attention,
                    excluded: excluded, skipped: skipped)
    }
}

/// One backup's line on the outcome screen.
struct OutcomeDestinationLine: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let needsAttention: Bool
}

/// Everything a finished transfer row shows for a completed, failed or
/// interrupted transfer on Mac, iPad and iPhone.
///
/// It only *presents* the verdict: `CompletionVerdict` and the state-aware
/// `CompletionVerdictPresentation.make(state:…)` decide it. Guidance, state,
/// issue lines, counts and duration wording all live here so no view has its
/// own copy of them.
struct TransferOutcomePresentation: Equatable, Sendable {
    /// The file list shows at most this many rows; the export has them all.
    static let fileListLimit = 1_000

    // Historical verification and a live erase claim have different
    // lifetimes. Neither a normal eject nor a pending refresh is an alarm.
    enum LiveHold: Sendable, Equatable {
        case ejected, rechecking
        /// The card or a backup was unplugged, or BitMatch was reopened.
        /// Nothing is known to be wrong, and nothing can be confirmed now.
        case notConnected
        var title: String { self == .rechecking ? "Rechecking" : "Verified at transfer" }
        var symbol: String {
            switch self {
            case .ejected: "eject.circle"
            case .rechecking: "clock"
            case .notConnected: "checkmark.circle"
            }
        }
        var guidance: String {
            switch self {
            case .ejected: "Card ejected. The saved result is in History."
            case .rechecking: "Wait for the check before erasing."
            case .notConnected: "BitMatch can't check it right now. To erase this card later, connect it and run it again first."
            }
        }
    }
    private(set) var liveHold: LiveHold? = nil
    private(set) var verdict: CompletionVerdictPresentation
    private(set) var safetyState: CardSafetyState
    /// The selected-file plan verified with only recognized metadata omitted.
    /// Presentation only: whole-card safety and eject permission stay unchanged.
    let selectedFilesVerified: Bool
    /// The one sentence about the source card. Exactly one source of truth.
    private(set) var guidance: String
    /// The card's display name ("The card" when unknown), for the eject
    /// button's label.
    let cardName: String
    /// "N files failed", errors, warnings. Empty when interrupted or verified.
    let issueLines: [String]
    /// Failed media files with their sibling sidecars. Presentation only.
    let clipFailureLines: [String]
    /// Amber advisory wording that never participates in the safety verdict.
    let advisoryLines: [String]
    /// "Completed in …", or "Stopped after …" for an interrupted transfer.
    let durationLabel: String?
    let phaseDurationLabel: String?
    let counts: OutcomeFileCounts
    /// Bytes of verified files, summed over every backup. Nil when
    /// nothing was verified; never the source folder size.
    let bytesVerified: Int64?
    let verificationModeLabel: String?
    let destinations: [OutcomeDestinationLine]
    let rowCount: Int
    let rowsTruncated: Bool
    let canRetry: Bool
    let canExport: Bool
    let primaryAction: OutcomePrimaryAction
    let showsNewTransfer: Bool
    let newTransferHelp: String?
    private(set) var copySummary: String
    /// The hero's one evidence sentence. Claims exactly what the mode did.
    let heroSubtitle: String

    /// Keep the original file counts and destination results in the detail,
    /// but never repeat a historical green verdict as current guidance.
    func withholdingLiveClaim(_ hold: LiveHold? = nil) -> Self {
        guard safetyState == .safeToErase else { return self }
        var value = self
        value.safetyState = .needsAttention
        value.liveHold = hold
        value.guidance = hold?.guidance ?? "Keep the card. Verify again before erasing."
        value.verdict = CompletionVerdictPresentation(
            title: value.finishTitle, detail: "At transfer · \(verdict.detail)",
            symbol: hold?.symbol ?? value.safetyState.symbol, sourceGuidance: value.guidance)
        value.copySummary = "\(cardName) · \(value.verdict.detail) · \(value.guidance)"
        return value
    }

    var isInterrupted: Bool { safetyState == .interrupted }

    /// Spoken when the screen appears (audit C3).
    var announcement: String { "\(finishTitle). \(verdict.detail)" }

    var canEject: Bool { safetyState.canEject }
    var tint: CardSafetyTint { liveHold != nil || selectedFilesVerified ? .gray : safetyState.tint }
    var showsBackupRowsInline: Bool { liveHold == nil && safetyState == .needsAttention && !destinations.isEmpty }

    /// Main-screen guidance for an actual problem or a whole-card verdict.
    /// An intentional metadata selection keeps its scope in detailed evidence.
    var bannerGuidance: String? {
        if selectedFilesVerified { return nil }
        // Quick, failed, and interrupted details already carry the warning.
        // Safe and needs-attention states still benefit from one next-step
        // sentence, but never repeat the source name.
        return switch safetyState {
        case .safeToErase, .needsAttention: guidance
        default: nil
        }
    }

    /// Exactly the words visible in the verdict banner, kept testable apart
    /// from SwiftUI rendering.
    var visibleVerdictText: String {
        [finishTitle, verdict.detail, bannerGuidance]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    /// The single-line Finish title. The view lays the card and verdict out as
    /// separate title-sized runs so only the card name can middle-truncate.
    var finishTitle: String {
        finishTitlePlacesCardFirst
            ? "\(cardName) \(finishVerdictWords)"
            : "\(finishVerdictWords) — \(cardName)"
    }

    var finishTitlePlacesCardFirst: Bool {
        if liveHold != nil || selectedFilesVerified { return false }
        return switch safetyState {
        case .failed, .interrupted: false
        default: true
        }
    }

    var finishVerdictWords: String {
        if let liveHold { return liveHold.title }
        if selectedFilesVerified { return "Selected files verified" }
        return switch safetyState {
        case .safeToErase: "is safe to erase"
        case .copiedNotVerified: "copied, not verified"
        case .needsAttention: "needs attention"
        case .failed: "Transfer failed"
        case .interrupted: "Transfer interrupted"
        case .waiting: "is waiting"
        case .preparing: "is preparing"
        case .copying: "is copying"
        case .verifying: "is verifying"
        case .finishing: "is finishing"
        }
    }

    static func shouldAutoEject(safetyState: CardSafetyState) -> Bool {
        safetyState.canEject
    }

    /// Reuse the saved classifier, exact selected-plan and final-handoff proof.
    /// A legacy status string or an empty digest cannot establish this result.
    /// The selected-files claim is quiet and gray, so it must not hide an
    /// earlier attempt's card fault: with the history in view it holds only
    /// when the lineage would also allow a safe claim.
    static func hasVerifiedSelectedFiles(_ record: LocalTransferRecord, in records: [LocalTransferRecord]) -> Bool {
        hasVerifiedSelectedFiles(record) && !SourceFaultLineage.assess(for: record, in: records).preventsSafeToEraseClaim
    }

    /// A skipped Finder view file passes only because the journal's own
    /// qualification above already requires the record's skips to be proven
    /// (`TransferJournal.permitsExpectedExclusionQueueContinuation` applies
    /// the one predicate); this never re-derives that rule.
    static func hasVerifiedSelectedFiles(_ record: LocalTransferRecord) -> Bool {
        TransferJournal.permitsExpectedExclusionQueueContinuation(record)
            || (record.state == .completed && CardFolderScope.isSubfolder(record)
                && TransferLibraryPresentation.safetyStateIgnoringLineage(for: record) == .safeToErase)
    }

    static func make(
        state: OperationState,
        rows: [ResultRow],
        destinations: [URL],
        hasErrors: Bool,
        hasCriticalErrors: Bool,
        errorCount: Int,
        warningCount: Int,
        duration: TimeInterval?,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        sourceFileCount: Int? = nil,
        sourceBytes: Int64? = nil,
        verificationMode: VerificationMode?,
        canRetry: Bool,
        canExport: Bool,
        sourceName: String = "",
        completionReason: String? = nil,
        independentDestinationCount: Int? = nil,
        selectedFileVerificationQualified: Bool = false,
        folderOnly: Bool = false,
        priorSourceFault: Bool = false,
        lineageIncomplete: Bool = false,
        mediaConcern: String? = nil
    ) -> Self {
        // `sourceName` passes through raw: `CompletionVerdictPresentation`
        // owns the empty-name fallback and its "The card" / "the card"
        // casing, so it must see "" here, not an already-capitalized default.
        let card = sourceName.isEmpty ? "The card" : sourceName
        let groups = DestinationResultSummary.make(rows: rows, destinations: destinations, verificationMode: verificationMode)
        var unconfirmed: Set<UUID> = []
        for group in groups where !group.hasKnownBackup || !group.conflictingPaths.isEmpty {
            for row in group.rows where !group.confirms(row) { unconfirmed.insert(row.id) }
        }
        let hasErrors = hasErrors || !unconfirmed.isEmpty
        let resolved = CompletionVerdict.resolve(
            state: state,
            rows: rows,
            hasErrors: hasErrors,
            hasCriticalErrors: hasCriticalErrors
        )
        // Two folders on one drive are one backup in the wording, never two.
        let claimedDestinationCount = min(
            destinations.count,
            max(0, independentDestinationCount ?? destinations.count)
        )
        let baseVerdict = CompletionVerdictPresentation.make(
            state: state,
            rows: rows,
            hasErrors: hasErrors,
            hasCriticalErrors: hasCriticalErrors,
            cardName: sourceName,
            backupCount: claimedDestinationCount
        )
        let resolvedSafetyState = CardSafetyState.make(state: state, verdict: resolved)
        // A verified retry does not clear an earlier attempt's source
        // fault: the backup may be verified while the card stays unsafe
        // to erase. Only an otherwise safe verdict is downgraded.
        let safetyState = (priorSourceFault || lineageIncomplete || mediaConcern != nil) && resolvedSafetyState == .safeToErase
            ? CardSafetyState.needsAttention : resolvedSafetyState
        let counts = OutcomeFileCounts.make(rows: rows, verificationMode: verificationMode, unconfirmed: unconfirmed)
        // History may contain a reversed clock or a finite interval outside
        // the integer range. Omit that measurement on every surface.
        let duration = duration.flatMap { wholeSeconds($0) == nil ? nil : $0 }
        // The caller supplies the journal's persisted classifier/coverage/handoff
        // qualification. Status text alone must never hide a failed transfer.
        let selectedFilesVerified = selectedFileVerificationQualified
            && resolvedSafetyState == .needsAttention && verificationMode != nil && verificationMode != .quick
            && (counts.excluded > 0 || folderOnly) && counts.verified > 0
            && !priorSourceFault && !lineageIncomplete && mediaConcern == nil
            && counts.needsAttention == 0 && counts.copiedNotVerified == 0
            && TransferCompletion.verifiedEvidenceAgrees(rows)
            && !hasErrors && !hasCriticalErrors && errorCount == 0 && warningCount == 0
        let selectedEvidence = Self.sourceEvidence(rows.filter { !$0.isOmittedBySelection })

        let verifiedBytes = TransferByteCount.total(
            rows.lazy.filter { verificationMode != .quick && !unconfirmed.contains($0.id) && Self.isVerified($0) }.map(\.size)
        )

        let needsRetry = safetyState == .failed
            || safetyState == .interrupted
            || safetyState == .needsAttention
        // Files the mode claims were checked: skipped Finder view files were
        // never copied, so they are named on their own, not counted here.
        let copiedRows = counts.skipped == 0 ? rows : rows.filter { !$0.isSkippedFinderMetadata }
        let sourceEvidence = sourceEvidence(copiedRows)
        let skippedFileCount = Set(rows.filter(\.isSkippedFinderMetadata).map(\.path)).count
        let algorithm = algorithmLabel(verificationMode)
        let destinationNames = groups.prefix(destinations.count).map { $0.issueTitle ?? $0.title }
        let allFilesReused = safetyState == .safeToErase
            && !copiedRows.isEmpty
            && copiedRows.allSatisfy { $0.isVerifiedStatus && $0.wasReused }
        let reason = issueReason(
            safetyState: safetyState,
            completionDetail: baseVerdict.detail,
            counts: counts,
            errorCount: errorCount,
            warningCount: warningCount,
            completionReason: completionReason,
            rows: rows,
            groups: groups
        )
        let allowsRetry = canRetry && !selectedFilesVerified && (
            safetyState == .needsAttention || safetyState == .failed || safetyState == .interrupted
        )
        // Never leave the finish screen without a way forward. Interrupted
        // transfers offer both actions; otherwise New Transfer is required
        // whenever Retry cannot be offered.
        let showsNewTransfer = !allowsRetry || safetyState == .interrupted

        let verdict = CompletionVerdictPresentation(
            title: selectedFilesVerified ? "Selected files verified" : baseVerdict.title,
            detail: selectedFilesVerified ? "\(selectedEvidence.fileCount) \(selectedEvidence.fileCount == 1 ? "file" : "files") verified on \(destinations.count) \(destinations.count == 1 ? "destination" : "destinations")" : bannerDetail(
                safetyState: safetyState,
                sourceFileCount: sourceFileCount ?? sourceEvidence.fileCount,
                sourceBytes: sourceBytes ?? sourceEvidence.bytes,
                destinations: destinationNames.map { shortenedDestinationName($0) },
                algorithm: algorithm,
                duration: duration,
                reason: reason,
                allFilesReused: allFilesReused,
                fallback: baseVerdict.detail,
                skippedFileCount: skippedFileCount
            ),
            symbol: selectedFilesVerified ? "checkmark.circle" : safetyState.symbol,
            // The banner names the card once. All guidance comes from the
            // nameless form, including Quick and needs-attention outcomes.
            sourceGuidance: selectedFilesVerified
                ? (counts.excluded > 0
                    ? "AppleDouble companions were intentionally excluded; the whole card is not backed up."
                    : CardFolderScope.guidance)
                : CompletionVerdictPresentation.make(
                state: state,
                rows: rows,
                hasErrors: hasErrors,
                hasCriticalErrors: hasCriticalErrors,
                backupCount: claimedDestinationCount
            ).sourceGuidance
        )

        return Self(
            verdict: verdict,
            safetyState: safetyState,
            selectedFilesVerified: selectedFilesVerified,
            guidance: verdict.sourceGuidance,
            cardName: card,
            issueLines: selectedFilesVerified ? [] : makeIssueLines(
                safetyState: safetyState, counts: counts, errorCount: errorCount,
                warningCount: warningCount
            ),
            clipFailureLines: ResultPresentation.clipFailureDescriptions(rows),
            advisoryLines: [
                mediaConcern,
                priorSourceFault && resolvedSafetyState == .safeToErase
                    ? "An earlier attempt could not read this card reliably. This backup verified, but do not erase the card."
                    : mediaConcern == nil && lineageIncomplete && resolvedSafetyState == .safeToErase
                        ? "The record of earlier attempts is incomplete, so BitMatch cannot confirm how this card read before. This backup verified, but do not erase the card."
                        : nil,
                ResultPresentation.incompleteClipAdvisory(rows)
            ].compactMap { $0 },
            durationLabel: duration.map { makeDurationLabel(safetyState: safetyState, state: state, seconds: $0) },
            phaseDurationLabel: phaseDurationText(
                copySeconds: copyDurationSeconds,
                verifySeconds: verifyDurationSeconds,
                verificationMode: verificationMode
            ),
            counts: counts,
            bytesVerified: counts.verified > 0 ? verifiedBytes : nil,
            verificationModeLabel: algorithm,
            destinations: makeDestinationLines(groups: groups,
                interrupted: safetyState == .interrupted, verificationMode: verificationMode,
                selectedFilesVerified: selectedFilesVerified,
                skipsUnproven: Self.verdictNamesSkipMismatch(state: state, completionReason: completionReason)),
            rowCount: rows.count,
            rowsTruncated: rows.count > fileListLimit,
            canRetry: allowsRetry,
            canExport: canExport,
            primaryAction: allowsRetry && needsRetry ? .retry : .newTransfer,
            showsNewTransfer: showsNewTransfer,
            newTransferHelp: destinations.isEmpty ? nil : "Start again with the same destinations",
            copySummary: makeCopySummary(
                safetyState: safetyState,
                cardName: card,
                sourceBytes: sourceBytes,
                destinations: destinationNames,
                algorithm: algorithm,
                reason: reason,
                allFilesReused: allFilesReused,
                selectedFilesVerified: selectedFilesVerified
            ),
            heroSubtitle: makeHeroSubtitle(
                fileCount: sourceFileCount ?? sourceEvidence.fileCount,
                backupCount: destinations.count,
                sharedStorage: claimedDestinationCount < destinations.count,
                verificationMode: verificationMode,
                duration: duration
            )
        )
    }

    private static func makeHeroSubtitle(
        fileCount: Int,
        backupCount: Int,
        sharedStorage: Bool,
        verificationMode: VerificationMode?,
        duration: TimeInterval?
    ) -> String {
        let files = fileCount == 1 ? "1 file" : "\(fileCount) files"
        let counted = sharedStorage ? "\(backupCount) folders" : (backupCount <= 1 ? "the backup" : "\(backupCount) backups")
        let readBackFrom: String
        switch backupCount {
        case _ where sharedStorage: readBackFrom = counted
        case ...1: readBackFrom = "the backup"
        case 2: readBackFrom = "both backups"
        default: readBackFrom = "all \(backupCount) backups"
        }
        var sentence: String
        switch verificationMode {
        case .standard, .thorough:
            sentence = "\(files) read back from \(readBackFrom) and matched to the card"
        case .paranoid:
            sentence = "\(files) compared byte for byte and matched to the card on \(counted)"
        case .quick:
            sentence = "\(files) copied to \(counted); sizes checked, not verified"
        case nil:
            sentence = "\(files) copied to \(readBackFrom); verification not recorded"
        }
        sentence += "."
        if let duration, let seconds = wholeSeconds(duration), seconds > 0 { sentence += " \(durationText(duration))." }
        return sentence
    }

    // MARK: - Pieces

    /// Count a verified copy only while its readback evidence is present.
    static func isVerified(_ row: ResultRow) -> Bool {
        row.hasVerifiedCopyEvidence
    }

    /// Plain words for a row's status (audit L7: no emoji read aloud).
    static func statusLabel(for status: String) -> String {
        guard let outcome = ResultOutcome(statusText: status) else { return status }
        switch outcome {
        case .verified: return "Verified"
        case .copiedUnverified: return "Copied, not verified"
        case .excludedAppleDouble: return "Excluded AppleDouble"
        case .skippedFinderMetadata: return "Skipped Finder view file"
        case .checksumMismatch: return "Checksum mismatch"
        case .failed: return "Failed"
        }
    }

    /// Audit H12: one spoken stop per file result ("name, status, size,
    /// destination") instead of four or five separate VoiceOver stops per
    /// row, with no column names to say what "80 KB" means.
    static func accessibilityLabel(for row: ResultRow, destinationName: String? = nil) -> String {
        let name = URL(fileURLWithPath: row.path).lastPathComponent
        let status = statusLabel(for: row.status)
        let size = ByteCountPresentation.fileSize(row.size)
        let destination = destinationName ?? row.destination
        guard let destination, !destination.isEmpty else {
            return "\(name), \(status), \(size)"
        }
        return "\(name), \(status), \(size), \(destination)"
    }

    func emptyFileListText(issuesOnly: Bool) -> String {
        if rowCount == 0 {
            return isInterrupted
                ? "No files were recorded before the transfer was interrupted."
                : "No files were recorded."
        }
        return issuesOnly ? "No issues found." : "No files to show."
    }

    var truncationNote: String? {
        rowsTruncated
            ? "Showing \(Self.fileListLimit.formatted()) of \(rowCount.formatted()) files. Export a report for the full record."
            : nil
    }

    private static func makeIssueLines(
        safetyState: CardSafetyState,
        counts: OutcomeFileCounts,
        errorCount: Int,
        warningCount: Int
    ) -> [String] {
        // An interrupted run's unfinished files are not failures, and stopping
        // itself is logged as a warning: say neither.
        guard safetyState != .interrupted else { return [] }
        var lines: [String] = []
        if counts.needsAttention > 0 {
            lines.append(counts.needsAttention == 1
                ? "1 file failed"
                : "\(counts.needsAttention) files failed")
        }
        if counts.excluded > 0 {
            lines.append("\(counts.excluded) file \(counts.excluded == 1 ? "result" : "results") intentionally excluded")
        }
        // Quick mode's headline already says "copied, not verified"; an
        // identical issue line under it would only repeat the verdict.
        if counts.copiedNotVerified > 0, safetyState != .copiedNotVerified {
            lines.append(counts.copiedNotVerified == 1
                ? "1 file copied, not verified"
                : "\(counts.copiedNotVerified) files copied, not verified")
        }
        if errorCount > 0 {
            lines.append(errorCount == 1 ? "1 reported error" : "\(errorCount) reported errors")
        }
        if warningCount > 0 {
            lines.append(warningCount == 1 ? "1 warning" : "\(warningCount) warnings")
        }
        return lines
    }

    private static func makeDurationLabel(safetyState: CardSafetyState, state: OperationState, seconds: TimeInterval) -> String {
        let text = durationText(seconds)
        switch safetyState {
        case .interrupted: return "Stopped after \(text)"
        case .failed: return "Ended after \(text)"
        case .safeToErase, .copiedNotVerified, .needsAttention:
            if case .completed = state { return "Completed in \(text)" }
            return "Ended after \(text)"
        case .waiting, .preparing, .copying, .verifying, .finishing:
            return "Elapsed \(text)"
        }
    }

    private static func wholeSeconds(_ seconds: TimeInterval) -> Int? {
        guard seconds >= 0 else { return nil }
        return Int(exactly: seconds.rounded())
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        guard let total = wholeSeconds(seconds) else { return "unavailable" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)h \(minutes)m \(secs)s" }
        if minutes > 0 { return "\(minutes)m \(secs)s" }
        return "\(secs)s"
    }

    static func phaseDurationText(
        copySeconds: TimeInterval?,
        verifySeconds: TimeInterval?,
        verificationMode: VerificationMode?
    ) -> String? {
        guard copySeconds != nil || verifySeconds != nil else { return nil }
        let copy = copySeconds.map(phaseDurationText) ?? "unavailable"
        let verify: String
        if verificationMode == .quick {
            verify = "not performed"
        } else {
            verify = verifySeconds.map(phaseDurationText) ?? "unavailable"
        }
        return "Copy \(copy) · Verify \(verify)"
    }

    private static func phaseDurationText(_ seconds: TimeInterval) -> String {
        guard let total = wholeSeconds(seconds) else { return "unavailable" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours):" + String(format: "%02d:%02d", minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// The verdict's own words say the skipped-file records do not match.
    private static func verdictNamesSkipMismatch(state: OperationState, completionReason: String?) -> Bool {
        let mismatch = TransferCompletion.finderMetadataSkipMismatch
        if completionReason?.contains(mismatch) == true { return true }
        if case .completed(let info) = state { return info.message.contains(mismatch) }
        return false
    }

    private static func makeDestinationLines(
        groups: [DestinationResultSummary], interrupted: Bool, verificationMode: VerificationMode?,
        selectedFilesVerified: Bool, skipsUnproven: Bool = false
    ) -> [OutcomeDestinationLine] {
        groups.map { group in
            let summary = selectedFilesVerified ? group.hidingExclusions : group
            guard interrupted else {
                return OutcomeDestinationLine(
                    id: summary.id,
                    title: summary.title,
                    detail: summary.detail,
                    // A skip the verdict could not prove is not a calm line.
                    needsAttention: summary.needsAttention || (skipsUnproven && summary.skippedCount > 0)
                )
            }
            let verified = summary.rows.filter { verificationMode != .quick && summary.confirms($0) && Self.isVerified($0) }.count
            let copiedRows = summary.rows.filter { !$0.isSkippedFinderMetadata }
            let detail: String
            if !summary.hasKnownBackup || !summary.conflictingPaths.isEmpty {
                detail = "Interrupted. " + summary.detail
            } else if copiedRows.isEmpty {
                if summary.skippedCount > 0 {
                    let skips = summary.skippedCount == 1 ? "1 Finder view file skipped" : "\(summary.skippedCount) Finder view files skipped"
                    detail = "Interrupted before any files were copied; \(skips)"
                } else {
                    detail = "Interrupted before any files were recorded"
                }
            } else if verificationMode == .quick {
                let copied = summary.rows.filter(\.isSuccessStatus).count
                detail = "Interrupted: \(copied) copied, contents not verified"
            } else {
                detail = "Interrupted: \(verified) of \(copiedRows.count) files verified before the stop"
            }
            return OutcomeDestinationLine(
                id: summary.id,
                title: summary.title,
                detail: detail,
                needsAttention: true
            )
        }
    }

    private static func sourceEvidence(_ rows: [ResultRow]) -> (fileCount: Int, bytes: Int64?) {
        var sizes: [String: Int64] = [:]
        for row in rows where sizes[row.path] == nil { sizes[row.path] = row.size }
        return (sizes.count, TransferByteCount.total(sizes.values))
    }

    static func destinationDriveName(_ destination: URL) -> String {
        DestinationIdentityPresentation.title(for: destination)
    }

    static func shortenedDestinationName(_ name: String, limit: Int = 28) -> String {
        let characters = Array(name)
        guard limit >= 5, characters.count > limit else { return name }
        let visible = limit - 1
        let leading = (visible + 1) / 2
        let trailing = visible / 2
        return String(characters.prefix(leading)) + "…" + String(characters.suffix(trailing))
    }

    static func destinationLabel(_ destination: URL) -> String {
        let components = destination.standardizedFileURL.pathComponents
        guard components.count >= 3,
              components[0] == "/",
              components[1] == "Volumes" else {
            let drive = destinationDriveName(destination)
            let folder = destination.lastPathComponent
            return folder.isEmpty || folder == drive ? drive : "\(drive) › \(folder)"
        }
        let drive = components[2]
        let folderComponents = components.dropFirst(3)
        return folderComponents.isEmpty ? drive : "\(drive) › \(folderComponents.joined(separator: "/"))"
    }

    static func algorithmLabel(_ mode: VerificationMode?) -> String? {
        guard let mode else { return nil }
        switch mode {
        case .quick: return "Size check only"
        case .standard: return "SHA-256"
        case .thorough: return "SHA-256 + MD5"
        case .paranoid: return "Byte-by-byte + SHA-256"
        }
    }

    private static func issueReason(
        safetyState: CardSafetyState,
        completionDetail: String,
        counts: OutcomeFileCounts,
        errorCount: Int,
        warningCount: Int,
        completionReason: String?,
        rows: [ResultRow],
        groups: [DestinationResultSummary]
    ) -> String? {
        let recordedReason = completionReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch safetyState {
        case .needsAttention:
            if counts.needsAttention > 0 {
                if rows.contains(where: { !$0.isSuccessStatus && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue }) {
                    return "The card changed or could not be read consistently · Review all backups"
                }
                if rows.contains(where: { !$0.isSuccessStatus && $0.failureReason == ResultFailureReason.sourceReadFailed.rawValue }) {
                    return "The card could not be read · Review all backups"
                }
                let summaries = groups.filter { $0.issueCount > 0 }
                if summaries.count == 1, let summary = summaries.first {
                    let name = shortenedDestinationName(summary.issueTitle ?? summary.title)
                    let files = summary.issueCount == 1 ? "1 file failed" : "\(summary.issueCount) files failed"
                    if let reason = summary.sharedFailureReason { return "\(reason.backupLead(name)) · \(files)" }
                    return "\(files) on \(name)"
                }
                return counts.needsAttention == 1 ? "1 file failed" : "\(counts.needsAttention) files failed"
            }
            if groups.contains(where: { $0.reviewNote != nil }) { return "Backup results don’t agree. Keep the card." }
            if recordedReason?.isEmpty == false { return recordedReason }
            if errorCount > 0 { return errorCount == 1 ? "1 reported error" : "\(errorCount) reported errors" }
            if warningCount > 0 { return warningCount == 1 ? "1 warning" : "\(warningCount) warnings" }
            return completionDetail
        case .failed: return recordedReason?.isEmpty == false ? recordedReason : completionDetail
        case .interrupted: return recordedReason?.isEmpty == false ? recordedReason : nil
        default: return nil
        }
    }

    static func makeCopySummary(
        safetyState: CardSafetyState,
        cardName: String,
        sourceBytes: Int64?,
        destinations: [String],
        algorithm: String?,
        reason: String?,
        allFilesReused: Bool = false,
        selectedFilesVerified: Bool = false
    ) -> String {
        if safetyState == .waiting { return "\(cardName) · not started" }
        if selectedFilesVerified {
            return "\(cardName) · Selected files verified · \(naturalList(destinations))"
        }
        if allFilesReused {
            return "\(cardName) · Already on \(naturalList(destinations)) · verified, nothing new copied"
        }
        let verdict: String
        switch safetyState {
        case .waiting: verdict = "not started"
        case .preparing: verdict = "preparing"
        case .copying: verdict = "copying"
        case .verifying: verdict = "verifying"
        case .finishing: verdict = "finishing"
        case .safeToErase: verdict = "safe to erase"
        case .copiedNotVerified: verdict = "copied, not verified (size check only)"
        case .needsAttention: verdict = reason.map { "needs attention: \($0)" } ?? "needs attention"
        case .failed: verdict = reason.map { "failed: \($0)" } ?? "failed"
        case .interrupted: verdict = "interrupted"
        }
        var parts = [cardName]
        if let sourceBytes {
            parts.append(ByteCountPresentation.fileSize(sourceBytes))
        }
        parts.append(verdict)
        if safetyState.eraseWarning != nil { parts.append("do not erase the card") }
        // The algorithm names a check that passed, so only a safe card lists it.
        if let algorithm, safetyState == .safeToErase { parts.append(algorithm) }
        if !destinations.isEmpty { parts.append(destinations.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private static func bannerDetail(
        safetyState: CardSafetyState,
        sourceFileCount: Int,
        sourceBytes: Int64?,
        destinations: [String],
        algorithm: String?,
        duration: TimeInterval?,
        reason: String?,
        allFilesReused: Bool,
        fallback: String,
        skippedFileCount: Int = 0
    ) -> String {
        let destinationText = naturalList(destinations)
        // Named only on a safe verdict, which already proved the skips; the
        // words stay neutral, never "excluded".
        let skipped = skippedFileCount > 0
            ? "\(skippedFileCount) Finder view \(skippedFileCount == 1 ? "file" : "files") skipped" : nil
        switch safetyState {
        case .safeToErase:
            if allFilesReused {
                return ["Already on \(destinationText) · verified, nothing new copied", skipped]
                    .compactMap { $0 }
                    .joined(separator: " · ")
            }
            let files = sourceFileCount == 1 ? "1 file" : "\(sourceFileCount) files"
            let evidence = [files, sourceBytes.map(ByteCountPresentation.fileSize)].compactMap { $0 }.joined(separator: " · ")
            return ["\(evidence) verified on \(destinationText)", skipped, algorithm, duration.map(durationText)]
                .compactMap { $0 }
                .joined(separator: " · ")
        case .copiedNotVerified:
            return "Only file sizes were compared. Do not erase the card."
        case .needsAttention:
            return reason ?? fallback
        case .failed:
            let failure = reason ?? fallback
            let separator = failure.last.map { ".!?".contains($0) } == true ? " " : ". "
            return "\(failure)\(separator)Do not erase the card."
        case .interrupted:
            // Saved history distinguishes an explicit cancel from an
            // unexpected interruption. Carry that reason into Finish too.
            let interruption = reason ?? "The transfer stopped before every destination was verified."
            if interruption.localizedCaseInsensitiveContains("do not erase") { return interruption }
            let separator = interruption.last.map { ".!?".contains($0) } == true ? " " : ". "
            return "\(interruption)\(separator)Do not erase the card."
        case .waiting, .preparing, .copying, .verifying, .finishing:
            return fallback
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

/// Counts for a live results list, taken from the rows themselves.
struct LiveResultsCounts: Equatable {
    let verified: Int
    let copiedNotVerified: Int
    let issues: Int

    static func make(rows: [ResultRow]) -> Self {
        var verified = 0, copied = 0, issues = 0
        for row in rows {
            // A skipped Finder view file is neither copied nor an issue.
            if row.isSkippedFinderMetadata { continue }
            if !row.isSuccessStatus {
                issues += 1
            } else if TransferOutcomePresentation.isVerified(row) {
                verified += 1
            } else {
                copied += 1
            }
        }
        return Self(verified: verified, copiedNotVerified: copied, issues: issues)
    }

    /// What the "no issues" view says: "all verified" only when every row
    /// was verified (Promise 2).
    var noIssuesMessage: String? {
        guard issues == 0 else { return nil }
        switch (verified, copiedNotVerified) {
        case (0, 0): return nil
        case (1, 0): return "1 file verified"
        case (0, 1): return "1 file copied, not verified"
        case (_, 0): return "All \(verified) files verified"
        case (0, _): return "\(copiedNotVerified) files copied, not verified"
        default: return "\(verified) verified, \(copiedNotVerified) copied but not verified"
        }
    }
}
