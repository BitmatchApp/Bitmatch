import Foundation
import BitMatchEngine

extension TransferProgressPresentation {
    /// The one coordinator adapter used by every platform's running row.
    @MainActor
    static func make(coordinator: SharedAppCoordinator) -> Self {
        let smoothing = coordinator.progressPresentation
        return make(
            state: coordinator.operationState,
            isRunning: coordinator.isOperationInProgress,
            isStopping: coordinator.isStopping,
            progress: coordinator.progress,
            ioProgress: coordinator.liveProgress.ioProgress,
            minimumRateUptime: coordinator.liveProgress.rateFloorUptime,
            waitingForProgress: coordinator.liveProgress.waitingForProgress,
            slowerWrites: coordinator.liveProgress.activity.slowerWrites,
            sourceName: coordinator.presentedSourceURL.map(VolumeRoute.cardName(for:)),
            destinations: coordinator.presentedDestinationURLs,
            destinationNames: coordinator.presentedDestinationNames,
            speed: smoothing.formattedAverageDataRate,
            timeRemaining: smoothing.formattedTimeRemaining,
            elapsed: coordinator.operationDuration,
            // A failed file is a result row; the error list only fills when
            // the whole run ends. Old rows never count against a check.
            issueCount: coordinator.activeRunContext == nil
                ? coordinator.errorCount
                : max(coordinator.errorCount, coordinator.liveResults.problemCount),
            device: currentDevice(coordinator: coordinator)
        )
    }

    @MainActor
    private static func currentDevice(coordinator: SharedAppCoordinator) -> ProgressDevice {
        #if os(macOS)
        return .mac(isLaptop: MacPower.isLaptop)
        #else
        let keepsAwake = (UserDefaults.standard.object(forKey: "PreventAutoLockDuringTransfer") as? Bool) ?? true
        return .iOS(
            keepsScreenAwake: keepsAwake,
            backgroundSecondsLeft: coordinator.isInBackground ? coordinator.backgroundTimeRemainingSeconds : nil
        )
        #endif
    }
}

extension TransferOutcomePresentation {
    /// Retained for menu policy and presentation tests. Finished transfer rows
    /// use the same underlying factory with their immutable journal record.
    @MainActor
    static func make(coordinator: SharedAppCoordinator) -> Self {
        let record = coordinator.outcomeRecord
        let rows = record?.results ?? coordinator.results
        let recordedIssueCount = rows.filter {
            !$0.isSuccessStatus && !$0.isOmittedBySelection
        }.count
        let duration: TimeInterval? = record.flatMap { record in
            guard let started = record.startedAt, let ended = record.endedAt else { return nil }
            return ended.timeIntervalSince(started)
        }
        let isFinished = record.map { $0.state != .queued && $0.state != .running } ?? false
        let journalWriteFailed = record?.state == .running
            && coordinator.transferJournal.persistenceError != nil
            && !coordinator.isOperationInProgress
            && coordinator.operationState == .failed
        let history = coordinator.transferJournal.records
        let displayedState = journalWriteFailed
            ? OperationState.failed
            : record.flatMap { recordedState(for: $0, in: history) } ?? coordinator.operationState
        // A verified retry keeps an earlier attempt's source fault, and a
        // chain that cannot be walked is not evidence the card read fine.
        let lineageAssessment = record.map { SourceFaultLineage.assess(for: $0, in: history) }
            ?? SourceFaultLineage.Assessment.noFaultObserved
        let priorSourceFault = !lineageAssessment.faults.isEmpty
        let lineageIncomplete = lineageAssessment.preventsSafeToEraseClaim && !priorSourceFault
        let concern = record.flatMap { SourceFaultLineage.mediaConcern(for: $0, in: history) }
        // The lineage wording says "this backup verified"; only say it when
        // this record's own evidence would have called the card safe.
        let thisBackupVerified = record.map { TransferLibraryPresentation.safetyStateIgnoringLineage(for: $0) == .safeToErase } ?? false
        let presentation = make(
            // The journal is the durable terminal outcome. An unexpected
            // interruption may leave the live state `.failed`, but its saved
            // record is `.interrupted`; Finish and History must agree.
            state: displayedState,
            rows: rows,
            destinations: record?.resultDestinationURLs ?? [],
            hasErrors: record == nil ? coordinator.hasErrors : recordedIssueCount > 0,
            hasCriticalErrors: record == nil && coordinator.hasCriticalErrors,
            errorCount: record == nil ? coordinator.errorCount : recordedIssueCount,
            warningCount: coordinator.warningCount,
            duration: duration,
            copyDurationSeconds: record?.copyDurationSeconds,
            verifyDurationSeconds: record?.verifyDurationSeconds,
            sourceFileCount: nil,
            sourceBytes: nil,
            verificationMode: record?.verificationMode,
            canRetry: isFinished && record.map {
                TransferLibraryPresentation.actions(for: $0, history: coordinator.transferJournal.records).retry
            } == true,
            canExport: isFinished,
            sourceName: record?.title ?? coordinator.sourceURL.map(VolumeRoute.cardName(for:)) ?? "",
            completionReason: journalWriteFailed
                ? "Could not save transfer results. Keep the source and review History."
                : priorSourceFault && thisBackupVerified
                    ? "Another attempt could not read this card reliably. This backup verified, but do not erase the card."
                    : lineageIncomplete && thisBackupVerified
                        ? concern ?? "The record of other attempts is incomplete. This backup verified, but do not erase the card."
                        : record.map { recordedCompletionReason(for: $0) }
                            ?? (coordinator.operationState == .failed ? coordinator.queueMessage : nil),
            independentDestinationCount: record?.independentDestinationCount,
            selectedFileVerificationQualified: record.map {
                hasVerifiedSelectedFiles($0) && !priorSourceFault && !lineageIncomplete
            } ?? false,
            folderOnly: record.map(CardFolderScope.isSubfolder) == true,
            priorSourceFault: priorSourceFault,
            lineageIncomplete: lineageIncomplete,
            mediaConcern: concern
        )
        guard let record, !coordinator.hasLiveCardCheck(record.id) else { return presentation }
        return presentation.withholdingLiveClaim(coordinator.liveVerdictHold(record.id))
    }

    /// Translate a saved attempt into presentation state without treating an
    /// interrupted process as a user-requested cancellation in the journal.
    /// Lineage-blind form for callers that apply the lineage downgrade
    /// themselves (TransferFinishNotice takes it as parameters). Anything
    /// that shows a verdict must use the history-aware form.
    static func recordedState(for record: LocalTransferRecord) -> OperationState? {
        let reason = recordedCompletionReason(for: record)
        switch TransferLibraryPresentation.safetyStateIgnoringLineage(for: record) {
        case .safeToErase where CardFolderScope.isSubfolder(record):
            return .completed(.init(success: false, message: CardFolderScope.guidance))
        case .safeToErase:
            return .completed(.init(success: true, message: reason))
        default:
            return recordedState(for: record, in: [record])
        }
    }

    static func recordedState(for record: LocalTransferRecord, in history: [LocalTransferRecord]) -> OperationState? {
        let reason = recordedCompletionReason(for: record)
        switch TransferLibraryPresentation.safetyState(for: record, in: history) {
        case .safeToErase:
            return .completed(.init(success: true, message: reason))
        case .copiedNotVerified:
            return .completed(.init(success: false, message: reason, copiedNotVerified: true))
        case .needsAttention:
            return .completed(.init(success: false, message: reason))
        case .failed:
            return .failed
        case .interrupted:
            return .cancelled
        case .waiting, .preparing, .copying, .verifying, .finishing:
            // Even a direct caller bypassing `showsOutcomeSummary` must not
            // turn an active journal row into a verified finish.
            return .inProgress
        }
    }

    /// The running executor's optimistic completion is replaced only after
    /// the journal settles. An unexpected interruption stays distinct from
    /// a person pressing Cancel in the live operation state.
    static func settledLiveState(for record: LocalTransferRecord) -> OperationState? {
        guard record.state != .queued, record.state != .running else { return nil }
        if record.state == .interrupted { return .failed }
        return recordedState(for: record)
    }

    /// Keep the journal's original message in History and exports, but do not
    /// repeat a legacy success claim on Finish when its selected-file plan is
    /// missing and the shared saved verdict has been downgraded.
    static func recordedCompletionReason(for record: LocalTransferRecord) -> String {
        if record.plannedFileCounts == nil,
           (record.state == .completed || record.quickOnlyUnverified == true) {
            return "Original selected-file plan was not saved; whole-card coverage cannot be confirmed. Keep the source."
        }
        if record.state == .completed,
           TransferLibraryPresentation.safetyStateIgnoringLineage(for: record) != .safeToErase {
            return "Verification evidence is missing or inconsistent. Keep the source."
        }
        return record.summary
    }
}
