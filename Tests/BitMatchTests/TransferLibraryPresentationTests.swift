import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// The Transfers library and its banner on Mac, iPad and iPhone (UI plan
/// step 4.4). Green is only for verified transfers (promise 2), and every
/// state differs by word and symbol, not colour alone.
struct TransferLibraryPresentationTests {
    private let allStates: [LocalTransferState] = [.queued, .running, .interrupted, .completed, .issues, .failed, .cancelled]

    @Test func recreatedStagingPathIsNotDroppedFromTheNextSettlement() {
        var tracker = StagingWithdrawalTracker()
        let reused = "/backup/Reports/.bitmatch-staging-job"
        let older = "/backup/Reports/.bitmatch-staging-older"
        tracker.synchronize(generation: 1, intents: [reused: 1, older: 1])
        tracker.recordWithdrawn([reused, older])
        tracker.synchronize(generation: 2, intents: [reused: 2, older: 1])
        #expect(tracker.withdrawn == [older])
        tracker.recordWithdrawn([reused])
        #expect(tracker.withdrawn == [reused, older])
        tracker.synchronize(generation: 4, intents: [reused: 3, older: 4])
        #expect(tracker.withdrawn.isEmpty)
    }

    @Test func retainedStagingCleanupDoesNotChangeVerifiedVerdict() {
        var record = PresentationTestSupport.record(state: .completed)
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]
        let stage = record.destinations[0].url.appendingPathComponent("Reports/.bitmatch-staging-" + record.id.uuidString).path
        record.reportStagingPaths = [stage]
        record.cleanupOnlyStagingPaths = [stage]
        record.summary = "Verified. unexpected file(s) in \(stage) were left in place."
        #expect(record.hasPendingReportRecovery)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .safeToErase)
    }

    @Test func markingReportsHandledDoesNotChangeSafetyVerdict() {
        for state in [LocalTransferState.interrupted, .completed, .issues, .failed, .cancelled] {
            var record = PresentationTestSupport.record(state: state)
            record.pendingWithdrawalPaths = ["/backup/Reports/report.json"]
            let before = TransferLibraryPresentation.safetyState(for: record, in: [record])
            let after = TransferJournal.markingReportsHandled(record, date: Date(timeIntervalSince1970: 0))
            #expect(TransferLibraryPresentation.safetyState(for: after, in: [after]) == before)
            #expect(after.pendingWithdrawalPaths == nil)
        }
    }

    @Test func handledReportsKeepTheirPathsAndWarning() {
        var record = PresentationTestSupport.record(state: .interrupted)
        record.pendingWithdrawalPaths = ["/backup/Reports/report.pdf"]
        let handled = TransferJournal.markingReportsHandled(record)
        #expect(handled.summary.contains("/backup/Reports/report.pdf"))
        #expect(handled.summary.contains("may still read safe"))
    }

    @Test func authoritativeHandoffRequiresTheSavedSelectedFilePlan() throws {
        var record = PresentationTestSupport.record(state: .running)
        record.plannedFileCounts = nil
        let row = PresentationTestSupport.row(.verified, destination: record.destinations[0].url)
        #expect(throws: TransferPlanPersistenceError.self) {
            try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
                authoritativeRows: [row], priorWriteError: nil)
        }
        record.plannedFileCounts = [1]
        try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
            authoritativeRows: [row], priorWriteError: nil)
        let excluded = PresentationTestSupport.row(.excludedAppleDouble, destination: record.destinations[0].url)
        try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
            authoritativeRows: [row, excluded], priorWriteError: nil)
        // A link the card held is a failed row, not a selected file: the plan of
        // one regular file is still complete and the gate must let the verdict run.
        let link = ResultRow(path: "/Card/alias.mov", status: ResultOutcome.failed.statusText, size: 0, checksum: nil,
            destination: "Backup", destinationPath: record.destinations[0].url.appendingPathComponent("alias.mov").path,
            failureReason: ResultFailureReason.unsupportedSourceEntry.rawValue)
        try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
            authoritativeRows: [row, excluded, link], priorWriteError: nil)
        #expect(link.isInSelectedPlan == false)
        #expect(row.isInSelectedPlan)
        record.plannedFileCounts = [2]
        #expect(throws: TransferPlanPersistenceError.self) {
            try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
                authoritativeRows: [row], priorWriteError: nil)
        }
        record.plannedFileCounts = [1]
        #expect(throws: TransferPlanPersistenceError.self) {
            try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
                authoritativeRows: [row],
                priorWriteError: CocoaError(.fileWriteNoPermission))
        }
    }

    // A row count alone cannot authorize MHL or automatic reports. This
    // runs before the final journal verdict and uses the live rows.
    @MainActor @Test func livePlanRequiresOneDistinctOutputPerFileOnEveryBackup() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        var record = PresentationTestSupport.record(state: .running)
        record.destinations = try [folders.primary, folders.secondary].map(LocalTransferResource.init(url:))
        let first = URL(fileURLWithPath: "/tmp/Run/A", isDirectory: true)
        let second = URL(fileURLWithPath: "/tmp/Run/B", isDirectory: true)
        func row(_ source: String, _ output: String) -> ResultRow {
            ResultRow(path: "/Card/" + source, status: ResultOutcome.verified.statusText,
                size: 4, checksum: "abcd", destination: "Backup", destinationPath: output)
        }
        let a = row("a", "/private/tmp/Run/A/a")
        let b = row("a", "/tmp/Run/B/a")
        func check(_ paths: [URL], _ plan: [Int], _ rows: [ResultRow]) throws {
            record.runDestinationURLs = paths
            record.plannedFileCounts = plan
            try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 2,
                authoritativeRows: rows, priorWriteError: nil)
        }
        try check([first, second], [1, 1], [a, b])
        // Planned and live attempts can have the same counts but different files.
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, second], [1, 1], [a, row("b", "/tmp/Run/B/b")])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, second], [2, 2], [a, row("b", "/tmp/Run/A/a"), b, row("b", "/tmp/Run/B/b")])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, first], [1, 1], [a])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, URL(fileURLWithPath: "/private/tmp/Run/A")], [0, 0], [])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first], [1, 1], [a, b])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, second], [1, 1], [row("a", first.path), b])
        }
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, first.appendingPathComponent("Inside")], [1, 1],
                [a, row("a", "/tmp/Run/A/Inside/a")])
        }
        // The late failure is outside the live plan only if skipped at Start.
        let finder = ResultRow(path: "/Card/.DS_Store", status: ResultOutcome.failed.statusText,
            size: 4, checksum: nil, destination: "Backup", destinationPath: "/tmp/Run/A/.DS_Store")
        try check([first, second], [1, 1], [a, b])
        record.skippedFinderMetadataPaths = [".DS_Store"]
        #expect(throws: TransferPlanPersistenceError.self) {
            try check([first, second], [1, 1], [a, b, finder])
        }
        try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 2,
            authoritativeRows: [a, b, finder], skippedAtStartSourcePaths: [finder.path], priorWriteError: nil)
        #expect(record.results.isEmpty)
        #expect(record.skippedFinderMetadataPaths == [".DS_Store"])
    }

    @Test func savedPlanUsesTheRunBackupPath() throws {
        var record = PresentationTestSupport.record(state: .running)
        let moved = URL(fileURLWithPath: "/remounted/Backup", isDirectory: true)
        record.runDestinationURLs = [moved]
        record.plannedFileCounts = [1]
        let row = PresentationTestSupport.row(.verified, destination: moved)
        try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
            authoritativeRows: [row], priorWriteError: nil)
        record.results = [row]
        record.state = .completed
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == true)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .safeToErase)
        let scope = VerificationScopeEvidence(record: record)
        #expect(scope.recordedSelectedResults == 1)
        #expect(scope.recordedVerifiedResults == 1)
    }

    @Test func liveExecutorSuccessIsReconciledToTheSavedTerminalVerdict() {
        var record = PresentationTestSupport.record(state: .completed)
        record.plannedFileCounts = nil
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]
        let settled = TransferOutcomePresentation.settledLiveState(for: record)
        guard case .completed(let info) = settled else {
            Issue.record("Expected a completed-but-unsafe live verdict")
            return
        }
        #expect(info.success == false)

        record.state = .interrupted
        #expect(TransferOutcomePresentation.settledLiveState(for: record) == .failed)
        record.state = .cancelled
        #expect(TransferOutcomePresentation.settledLiveState(for: record) == .cancelled)
    }

    // MARK: - State labels

    /// Plant: in `TransferLibraryPresentation.stateLabel`, change the
    /// `.interrupted` label's `tone: .warning` to `tone: .verified`.
    @Test func interruptedIsNotGreen() {
        let label = TransferLibraryPresentation.stateLabel(for: PresentationTestSupport.record(state: .interrupted), in: [PresentationTestSupport.record(state: .interrupted)])
        #expect(label.tint != .green)
        #expect(label.tint == .amber)
    }

    @Test func completedQuickTransferIsNotGreen() {
        var record = PresentationTestSupport.record(state: .completed, verificationMode: .quick)
        record.results = [PresentationTestSupport.row(.copiedUnverified, destination: record.destinations[0].url)]
        record.quickOnlyUnverified = true
        let label = TransferLibraryPresentation.stateLabel(for: record, in: [record])
        #expect(label.tint != .green)
        #expect(label.title == "Copied, not verified")
    }

    @Test func failureReasonIsSurfacedInHistoryWords() {
        let space = ResultRow(path: "/card/clip.mov", status: ResultOutcome.failed.statusText,
                              size: 4, checksum: nil, destination: "Backup", failureReason: "outOfSpace")
        #expect(TransferHistoryResultPresentation.statusText(for: space, mode: .standard).hasSuffix(" · backup out of space"))
        let companion = ResultRow(path: "/card/._clip.mov", status: ResultOutcome.failed.statusText,
                                  size: 4, checksum: nil, destination: "Backup", failureReason: "companionConflict")
        #expect(TransferHistoryResultPresentation.statusText(for: companion, mode: .standard)
            .hasSuffix(" · the backup keeps its own hidden companion file"))
        let plain = ResultRow(path: "/card/clip.mov", status: ResultOutcome.failed.statusText,
                              size: 4, checksum: nil, destination: "Backup")
        #expect(TransferHistoryResultPresentation.statusText(for: plain, mode: .standard) == ResultOutcome.failed.statusText)
    }

    @Test func failedReadbackMarkingIsSurfacedInHistoryWords() {
        let marked = ResultRow(path: "/card/clip.mov", status: ResultOutcome.checksumMismatch.statusText,
                               size: 4, checksum: nil, destination: "Backup", failedOutputMarking: "marked")
        #expect(TransferHistoryResultPresentation.statusText(for: marked, mode: .standard)
            == "⚠️ Checksum Mismatch · failed file renamed with .bitmatch-failed suffix")
        let occupied = ResultRow(path: "/card/clip.mov", status: ResultOutcome.checksumMismatch.statusText,
                                 size: 4, checksum: nil, destination: "Backup", failedOutputMarking: "nameOccupied")
        #expect(TransferHistoryResultPresentation.statusText(for: occupied, mode: .standard)
            .contains("could not be renamed (marked name already in use), still at original name"))
        let unmarked = ResultRow(path: "/card/clip.mov", status: ResultOutcome.checksumMismatch.statusText,
                                 size: 4, checksum: nil, destination: "Backup")
        #expect(TransferHistoryResultPresentation.statusText(for: unmarked, mode: .standard) == "⚠️ Checksum Mismatch")
        let recovered = ResultRow(path: "/card/clip.mov", status: ResultOutcome.verified.statusText,
                                  size: 4, checksum: "abc", destination: "Backup",
                                  failedOutputMarking: "marked", recopyOutcome: "recovered")
        #expect(TransferHistoryResultPresentation.statusText(for: recovered, mode: .thorough)
            == "✅ Verified · recovered after one re-copy (first copy failed verification)")
        let unrestored = ResultRow(path: "/card/clip.mov", status: ResultOutcome.checksumMismatch.statusText,
                                   size: 4, checksum: nil, destination: "Backup", failedOutputMarking: "swappedNotRestored")
        #expect(TransferHistoryResultPresentation.statusText(for: unrestored, mode: .standard)
            .contains("moved to the .bitmatch-failed name after changing during renaming"))
    }

    @Test func journalQuickResultUsesCopiedNotVerifiedWords() {
        var record = PresentationTestSupport.record(state: .issues, verificationMode: .quick)
        record.results = [PresentationTestSupport.row(.copiedUnverified, destination: record.destinations[0].url)]
        record.quickOnlyUnverified = true

        let label = TransferLibraryPresentation.stateLabel(for: record, in: [record])
        #expect(label.title == "Copied, not verified")
        #expect(label.tint != .green)
        #expect(label.accessibilityLabel == "Copied, not verified: size check only")
    }

    @Test func quickReportFailureDoesNotLookLikeAnOrdinarySizeOnlyCopy() {
        var record = PresentationTestSupport.record(state: .issues, verificationMode: .quick)
        record.results = [PresentationTestSupport.row(.copiedUnverified, destination: record.destinations[0].url)]
        record.summary = "The report could not be saved."
        record.quickOnlyUnverified = false

        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        #expect(TransferLibraryPresentation.stateLabel(for: record, in: [record]).title == "Needs attention")

        // A pre-upgrade Quick record has no reliable distinction between a
        // clean size-only copy and another failed step, so remain conservative.
        record.quickOnlyUnverified = nil
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
    }

    @Test func quickRecordCannotBeSafeEvenWhenRowsClaimVerified() {
        var record = PresentationTestSupport.record(state: .completed, verificationMode: .quick)
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]

        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        #expect(TransferLibraryPresentation.stateLabel(for: record, in: [record]).tint != .green)
    }

    @Test @MainActor func quickCopiedOnlyHistoryNeedsItsOriginalSelectedPlan() {
        var record = PresentationTestSupport.record(state: .issues, verificationMode: .quick)
        record.results = [PresentationTestSupport.row(.copiedUnverified, destination: record.destinations[0].url)]
        record.quickOnlyUnverified = true
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .copiedNotVerified)

        record.plannedFileCounts = nil
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        #expect(TransferLibraryPresentation.stateLabel(for: record, in: [record]).tint != .green)
        #expect(TransferOutcomePresentation.recordedCompletionReason(for: record).contains("selected-file plan was not saved"))
        #expect(record.results.count == 1)
    }

    /// Only a completed, checksum-verified transfer is green.
    /// Plant: in `TransferLibraryPresentation.stateLabel`, change the
    /// `.issues` label's `tone: .warning` to `tone: .verified`.
    @Test func onlyCompletedIsGreen() {
        for state in allStates {
            var record = PresentationTestSupport.record(state: state)
            if state == .completed {
                record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]
            }
            let label = TransferLibraryPresentation.stateLabel(for: record, in: [record])
            #expect((label.tint == .green) == (state == .completed), "\(state)")
        }
    }

    @Test func completedWithoutVerifiedEvidenceIsNotGreen() {
        var record = PresentationTestSupport.record(state: .completed)
        record.results = [PresentationTestSupport.row(.copiedUnverified)]
        let label = TransferLibraryPresentation.stateLabel(for: record, in: [record])
        #expect(label.title == "Needs attention")
        #expect(label.tint != .green)
    }

    @Test func emptyEvidenceDoesNotImplyAnEmptySourceOrACompleteCheck() {
        let record = PresentationTestSupport.record(state: .interrupted)
        let evidence = VerificationScopeEvidence(record: record)
        #expect(evidence.historyCounts == "No results were saved for the selected files.")
        #expect(TransferLibraryPresentation.detailLine(destinationCount: 1, fileCount: 0)
            == "1 destination · No selected files recorded")
    }

    @Test func historyDescribesPastVerificationAndDoesNotRepeatAWithdrawnClaim() {
        var record = PresentationTestSupport.record(state: .completed)
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]
        record.summary = "Safe to erase"
        let saved = TransferLibraryPresentation.rowPresentation(for: record, in: [record]).stateLabel
        #expect(VerificationScopeEvidence(record: record).historyCounts == "1 source file · 1 saved result marked verified")
        #expect(saved.title == "Safe to erase")
        #expect(saved.historyTitle == "Verified at transfer")
        #expect(saved.historyAccessibilityLabel == saved.historyTitle)

        record.plannedFileCounts = [2]
        let incomplete = TransferLibraryPresentation.rowPresentation(for: record, in: [record]).stateLabel
        #expect(incomplete.historyTitle == "Needs attention")
        #expect(incomplete.historyAccessibilityLabel == incomplete.historyTitle)
        let message = TransferLibraryPresentation.historyMessage(for: record, in: [record], safety: .needsAttention)
        #expect(!message.localizedCaseInsensitiveContains("safe to erase"))
        #expect(message.contains("can’t confirm"))
    }

    @Test func completedRecordWithMissingPlannedResultIsNotSafe() {
        var record = PresentationTestSupport.record(state: .completed)
        record.plannedFileCounts = [2]
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]

        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        #expect(TransferLibraryPresentation.stateLabel(for: record, in: [record]).tint != .green)

        // An older journal can show verified rows without proving that they
        // covered the selected source set.
        record.plannedFileCounts = nil
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
    }

    @Test func duplicateVerifiedPathCannotHideMissingPlannedFile() {
        var record = PresentationTestSupport.record(state: .completed)
        record.plannedFileCounts = [2]
        let row = PresentationTestSupport.row(.verified, destination: record.destinations[0].url)
        record.results = [row, row]

        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
    }

    @Test @MainActor func savedInterruptionKeepsItsHistoryWordingOnFinish() throws {
        var record = PresentationTestSupport.record(state: .interrupted)
        record.summary = "Transfer interrupted unexpectedly; partial results retained."
        let state = try #require(TransferOutcomePresentation.recordedState(for: record))
        let finish = TransferOutcomePresentation.make(
            state: state, rows: [], destinations: record.destinations.map(\.url),
            hasErrors: false, hasCriticalErrors: false, errorCount: 0, warningCount: 0,
            duration: nil, verificationMode: record.verificationMode,
            canRetry: true, canExport: true, sourceName: record.title,
            completionReason: record.summary
        )

        #expect(finish.safetyState == TransferLibraryPresentation.safetyState(for: record, in: [record]))
        #expect(finish.finishTitle.contains("Transfer interrupted"))
        #expect(finish.visibleVerdictText.contains("interrupted unexpectedly"))
        #expect(finish.visibleVerdictText.contains("Do not erase"))

        record.state = .cancelled
        record.summary = "Cancelled by user."
        #expect(TransferOutcomePresentation.recordedState(for: record) == .cancelled)
        let cancelled = TransferOutcomePresentation.make(
            state: try #require(TransferOutcomePresentation.recordedState(for: record)),
            rows: [], destinations: record.destinations.map(\.url),
            hasErrors: false, hasCriticalErrors: false, errorCount: 0, warningCount: 0,
            duration: nil, verificationMode: record.verificationMode,
            canRetry: true, canExport: true, sourceName: record.title,
            completionReason: record.summary
        )
        #expect(cancelled.visibleVerdictText.contains("Cancelled by user"))
        record.state = .failed
        #expect(TransferOutcomePresentation.recordedState(for: record) == .failed)
    }

    @Test @MainActor func legacyCompletedFinishDoesNotRepeatAnUnprovableSavedSuccess() throws {
        var record = PresentationTestSupport.record(state: .completed)
        record.plannedFileCounts = nil
        record.summary = "Selected files verified"
        record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]

        let reason = TransferOutcomePresentation.recordedCompletionReason(for: record)
        let state = try #require(TransferOutcomePresentation.recordedState(for: record))
        if case .completed(let info) = state {
            #expect(info.message == reason)
            #expect(!info.message.contains("Selected files verified"))
        } else {
            Issue.record("Expected a completed review state for legacy History")
        }
        let finish = TransferOutcomePresentation.make(
            state: state, rows: record.results, destinations: record.destinations.map(\.url),
            hasErrors: false, hasCriticalErrors: false, errorCount: 0, warningCount: 0,
            duration: nil, verificationMode: record.verificationMode,
            canRetry: true, canExport: true, sourceName: record.title,
            completionReason: reason
        )

        #expect(finish.safetyState == .needsAttention)
        #expect(finish.visibleVerdictText.contains("Original selected-file plan was not saved"))
        #expect(finish.visibleVerdictText.contains("Keep the source"))
        #expect(!finish.visibleVerdictText.contains("Selected files verified"))
        #expect(!finish.visibleVerdictText.contains("0 files had problems"))
        #expect(finish.guidance == "Do not erase the card. These results don't establish a complete verified backup.")
        #expect(record.summary == "Selected files verified")
    }

    @Test func completedHistoryRequiresEveryPlannedSelectedFileOncePerDestination() {
        var record = PresentationTestSupport.record(state: .completed)
        let destination = record.destinations[0].url
        let first = PresentationTestSupport.row(.verified, destination: destination)
        let duplicate = ResultRow(path: first.path, status: first.status, size: first.size,
                                  checksum: first.checksum, destination: first.destination,
                                  destinationPath: first.destinationPath)
        let second = ResultRow(path: "/Card/A002.mov", status: ResultOutcome.verified.statusText,
                               size: 10, checksum: "def", destination: "Backup",
                               destinationPath: destination.appendingPathComponent("A002.mov").path)
        record.plannedFileCounts = [2]
        record.results = [first]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == false)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        record.results = [first, duplicate]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == false)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        record.results = [first, second]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == true)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .safeToErase)
        record.plannedFileCounts = [2, 2]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == false)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        record.plannedFileCounts = nil
        record.results = [first]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == nil)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
    }

    @Test func plannedSelectedCountDoesNotIncludeAppleDoubleExclusions() {
        var record = PresentationTestSupport.record(state: .completed)
        let destination = record.destinations[0].url
        record.plannedFileCounts = [1]
        record.results = [PresentationTestSupport.row(.verified, destination: destination),
                          ResultRow(path: "/Card/._A001.mov", status: ResultOutcome.excludedAppleDouble.statusText,
                                    size: 2, checksum: nil, destination: "Backup",
                                    destinationPath: destination.appendingPathComponent("._A001.mov").path)]
        #expect(TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == true)
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
    }

    /// Every pill supplies words and a symbol, so color is never the only cue.
    @Test func everyStateHasWordsAndASymbol() {
        let labels = allStates.map { state -> TransferLibraryPresentation.StateLabel in
            var record = PresentationTestSupport.record(state: state)
            if state == .completed {
                record.results = [PresentationTestSupport.row(.verified, destination: record.destinations[0].url)]
            }
            return TransferLibraryPresentation.stateLabel(for: record, in: [record])
        }
        #expect(labels.allSatisfy { !$0.title.isEmpty && !$0.systemImage.isEmpty })
        #expect(labels.allSatisfy { $0.rowDetail == nil })
    }

    // MARK: - Actions

    @MainActor @Test func collisionNeedsReviewEvenAfterReconnect() throws {
        var record = PresentationTestSupport.record(state: .issues)
        for (mark, reason) in [("exclusiveRenameUnavailable", ""), ("nameTooLong", ""),
                               ("nameOccupied", ""), ("swapped", ""), ("fileChanged", ""), ("markingFailed", ""),
                               ("markedButNotSynced", ""), ("swappedNotRestored", ""),
                               ("", ResultFailureReason.existingDestinationConflict.rawValue),
                               ("", ResultFailureReason.existingDestinationContentDiffers.rawValue)] {
            record.results = [ResultRow(path: "DCIM/clip.mov", status: ResultOutcome.failed.statusText,
                size: 10, checksum: nil, destination: "Backup",
                failedOutputMarking: mark.isEmpty ? nil : mark, failureReason: reason.isEmpty ? nil : reason)]
            let actions = TransferLibraryPresentation.actions(for: record)
            #expect(actions.reconnect && actions.export)
            #expect(!actions.retry && !actions.retryWithoutASCMHL)
            let warning = try #require(actions.folderConflict)
            #expect(warning.contains("empty folder"))
            let remote = RemoteSnapshotBuilder.row(record, history: [record], changed: false)
            #expect(remote.canRetry == false && remote.summary == warning)
            let action = TransferLibraryPresentation.reconnectAction
            #expect(action(record, [], 0, [record]) == .reviewConflict)
            #expect(action(record, [1], 0, [record]) == .none)
            #expect(action(record, [], nil, [record]) == .checkAgain)
            #expect(TransferLibraryPresentation.reconnectGuidance(for: record, stale: [])?.contains(warning) == true)
        }
        record.results = [ResultRow(path: "DCIM/clip.mov", status: ResultOutcome.verified.statusText,
            size: 10, checksum: "abc", destination: "Backup", failedOutputMarking: "marked", recopyOutcome: "recovered")]
        #expect(TransferLibraryPresentation.actions(for: record).retry)
    }

    @Test func reconnectOnlyOffersRetryAfterCheckingEveryFolder() throws {
        var record = PresentationTestSupport.record(state: .interrupted)
        let guidance = TransferLibraryPresentation.reconnectGuidance
        #expect(guidance(record, nil) == nil)
        let both = try #require(guidance(record, [0, 1]))
        #expect(both.contains("2 folders"))
        #expect(!both.contains("Retry"))
        for remaining in [[0], [1]] {
            let partial = try #require(guidance(record, remaining))
            #expect(partial.contains("One folder"))
            #expect(!partial.contains("Retry"))
            #expect(!partial.contains("All folders are connected"))
        }
        for state in allStates {
            record.state = state
            let connected = try #require(guidance(record, []))
            #expect(connected.contains("Retry") == TransferLibraryPresentation.actions(for: record).retry)
            #expect(connected.contains("queue") == (state == .queued))
        }
    }

    @Test func retryOnReconnectRequiresTheLatestCompleteCheckAndNoActiveRetry() {
        var record = PresentationTestSupport.record(state: .interrupted)
        let action = TransferLibraryPresentation.reconnectAction
        #expect(action(record, nil, nil, []) == .none)
        #expect(action(record, [0], 0, []) == .none)
        #expect(action(record, [1], 0, []) == .none)
        #expect(action(record, [], 0, []) == .retry)
        record.revision = 2
        #expect(action(record, [], 1, []) == .checkAgain)
        #expect(action(record, [], nil, []) == .checkAgain)
        var next = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: record.source, destinations: record.destinations,
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: true, projectID: nil, retryOf: record.id)
        for active in [LocalTransferState.queued, .running] {
            next.state = active
            #expect(action(record, [], 2, [next, record]) == .alreadyQueued)
        }
        for state in allStates {
            record.state = state
            #expect((action(record, [], 2, [record]) == .retry) == TransferLibraryPresentation.actions(for: record).retry)
        }
    }

    @Test func missingOriginalIdentityNeverSuggestsRetryWhileUnavailable() throws {
        var record = PresentationTestSupport.record(state: .failed)
        let data = try JSONEncoder().encode(record.source)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "resourceID")
        record.source = try JSONDecoder().decode(LocalTransferResource.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        let guidance = try #require(TransferLibraryPresentation.reconnectGuidance(for: record, stale: [0, 1]))
        #expect(guidance.contains("Check again"))
        #expect(guidance.contains("new transfer"))
        #expect(!guidance.contains("Retry"))
    }

    /// Project cards are retried from their project, never from the library.
    /// Plant: in `TransferLibraryPresentation.actions(state:isProjectCard:generateASCMHL:)`,
    /// change `let canRetry = state.canRetry && !isProjectCard` to `let canRetry = state.canRetry`.
    @Test func projectCardCannotBeRetriedHere() {
        let actions = TransferLibraryPresentation.actions(state: .issues, isProjectCard: true, generateASCMHL: true)
        #expect(!actions.retry)
        #expect(!actions.reconnect)
        #expect(!actions.retryWithoutASCMHL)
        #expect(actions.showsProjectReviewNote)
    }

    /// A running transfer has no finished evidence to export.
    /// Plant: change `actions.export = state != .queued && state != .running`
    /// to `actions.export = state != .queued`.
    @Test func runningTransferCannotBeExported() {
        let running = TransferLibraryPresentation.actions(state: .running, isProjectCard: false, generateASCMHL: true)
        #expect(!running.export)
        let interrupted = TransferLibraryPresentation.actions(state: .interrupted, isProjectCard: false, generateASCMHL: true)
        #expect(interrupted.export)
        #expect(interrupted.retry)
        #expect(interrupted.reconnect)
        #expect(interrupted.retryWithoutASCMHL)
    }

    // MARK: - Search

    /// Plant: in `TransferLibraryPresentation.matches`, change
    /// `([title, summary, projectName] + backupNames)` to `[title, summary, projectName]`.
    @Test func searchFindsBackupFolderName() {
        #expect(TransferLibraryPresentation.matches(search: "shuttle", title: "A001", summary: "Verified",
                                                    projectName: "", backupNames: ["RAID", "Shuttle_02"]))
        #expect(!TransferLibraryPresentation.matches(search: "B002", title: "A001", summary: "Verified",
                                                     projectName: "", backupNames: ["RAID"]))
    }

    @Test func clipSearchUsesTheRecordedCardAfterReconnect() {
        var record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "/Volumes/CARD 1/A/C001.MXF", destination: "SHUTTLE A"),
            PresentationTestSupport.clipRow(path: "/Volumes/CARD 1/B/C001.MXF", destination: "SHUTTLE B", outcome: .failed)
        ])
        record.runSourceURL = URL(fileURLWithPath: "/Volumes/CARD 1")
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "a/c001")?.clipLine == "C001.MXF on SHUTTLE A")
        #expect(index.match(for: record, search: "b/c001")?.clipLine == "C001.MXF on SHUTTLE B (failed)")
        #expect(index.match(for: record, search: "c001")?.clipLine == "C001.MXF on SHUTTLE A and 1 more clip")
        #expect(index.match(for: record, search: "/Volumes/CARD") == nil)
    }

    @Test func clipSearchGroupsRelativeAndAbsoluteEvidenceForOneSourceFile() {
        var record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "/var/card/CLIPS/take.wav", destination: "SSD"),
            PresentationTestSupport.clipRow(path: "CLIPS/take.wav", destination: "RAID", outcome: .failed)
        ])
        record.runSourceURL = URL(fileURLWithPath: "/private/var/card")
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "clips/take")?.clipLine == "take.wav on SSD and RAID (failed)")
    }

    @Test func caseInsensitiveClipSearchDoesNotCombineDistinctSourceFiles() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "CLIPS/Take.wav", destination: "SSD"),
            PresentationTestSupport.clipRow(path: "CLIPS/Take.wav", destination: "RAID"),
            PresentationTestSupport.clipRow(path: "CLIPS/TAKE.wav", destination: "SSD", outcome: .failed)
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "take")?.clipLine == "Take.wav on SSD and RAID and 1 more clip")
    }

    @Test func clipSearchKeepsMarkedFolderAcrossTemporaryPathAliases() {
        var record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "/var/card/\u{0301}Audio/take.wav", destination: "SSD")
        ])
        record.runSourceURL = URL(fileURLWithPath: "/private/var/card")
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "Audio/take")?.clipLine == "take.wav on SSD")
    }

    @Test func searchMatchesBothUnicodeSpellingsWithoutCombiningTheirEvidence() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "Day/Caf\u{00e9}.mov", destination: "SSD"),
            PresentationTestSupport.clipRow(path: "Day/Cafe\u{0301}.mov", destination: "RAID", outcome: .failed)
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "café")?.clipLine == "Café.mov on SSD and 1 more clip")
    }

    @Test func unknownAbsolutePathsStayDistinctWithoutIndexingPrivateParentFolders() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "/Volumes/OldCard/First/C001.MXF", destination: "SSD"),
            PresentationTestSupport.clipRow(path: "/Volumes/OldCard/Second/C001.MXF", destination: "RAID")
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])
        #expect(index.match(for: record, search: "OldCard/First") == nil)
        #expect(index.match(for: record, search: "C001")?.clipLine == "C001.MXF on SSD and 1 more clip")
    }

    @Test func clipSearchFindsExactFileName() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "DCIM/A001C003.MXF", destination: "SHUTTLE A")
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "A001C003.MXF")?.record.id == record.id)
    }

    @Test func clipSearchFindsPartialRelativePathCaseInsensitively() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "CONTENTS/CLIPS/C0001.MP4", destination: "SHUTTLE A")
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "clips/c0001") != nil)
        #expect(index.match(for: record, search: "c0001.mp4") != nil)
    }

    @Test func clipMatchLineNamesVerifiedDestinationsAndAdditionalClips() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE A"),
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE B"),
            PresentationTestSupport.clipRow(path: "DCIM/C0002.MP4", destination: "SHUTTLE A")
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "C000")?.clipLine
            == "C0001.MP4 on SHUTTLE A and SHUTTLE B and 1 more clip")
    }

    @Test func clipMatchLineCallsOutFailedAndUnverifiedCopies() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(
                path: "DCIM/C0001.MP4", destination: "SHUTTLE A", outcome: .failed
            ),
            PresentationTestSupport.clipRow(
                path: "DCIM/C0001.MP4", destination: "SHUTTLE B", outcome: .copiedUnverified
            )
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "C0001")?.clipLine
            == "C0001.MP4 on SHUTTLE A (failed) and SHUTTLE B (not verified)")
    }

    /// Plant: stop passing the saved verification mode into search-row
    /// classification; legacy Quick matches then lose their warning.
    @Test(arguments: [VerificationMode.quick, .standard, .thorough, .paranoid],
          [ResultOutcome.verified.statusText, "✅ Match", "✅ SHA-256 verified"])
    func clipSearchRespectsQuickModeEvenWhenSavedRowsClaimVerification(
        mode: VerificationMode, recordedStatus: String
    ) {
        let row = ResultRow(path: "DCIM/C0001.MP4", status: recordedStatus,
                            size: 10, checksum: "retained-checksum", destination: "SHUTTLE A")
        var record = PresentationTestSupport.record(state: .completed, verificationMode: mode)
        record.results = [row]
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        let suffix = mode == .quick ? " (not verified)" : ""
        #expect(index.match(for: record, search: "C0001")?.clipLine
            == "C0001.MP4 on SHUTTLE A" + suffix)
        #expect(record.results.map(\.status) == [recordedStatus])
        #expect(record.results.map(\.checksum) == ["retained-checksum"])
        #expect(record.results.map(\.id) == [row.id])
    }

    /// Plant: classify Quick before failure/exclusion checks; this would hide
    /// a failed or intentionally excluded destination behind "not verified".
    @Test func quickClipSearchKeepsDestinationFailureAndExclusionWarnings() {
        var record = PresentationTestSupport.record(state: .issues, verificationMode: .quick)
        record.results = [
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE A"),
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE B", outcome: .failed),
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE C", outcome: .excludedAppleDouble),
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE B"),
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE C")
        ]
        let statuses = record.results.map(\.status)
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "C0001")?.clipLine
            == "C0001.MP4 on SHUTTLE A (not verified), SHUTTLE B (failed), and SHUTTLE C (intentionally excluded)")
        #expect(record.results.map(\.status) == statuses)
    }

    @Test func clipIndexDoesNotTreatResultDestinationNamesAsClipText() {
        let record = PresentationTestSupport.recordWithRows([
            PresentationTestSupport.clipRow(path: "DCIM/C0001.MP4", destination: "SHUTTLE A")
        ])
        let index = TransferLibraryPresentation.SearchIndex(records: [record])

        #expect(index.match(for: record, search: "SHUTTLE A")?.record.id == nil)
    }

    // MARK: - Banner

    /// The banner on all three platforms counts failed and interrupted transfers.
    /// Plant: in `needsAttentionCount(states:)`, change
    /// `states.filter { $0 == .interrupted }.count` to `0`.
    @Test func bannerCountsFailedAndInterruptedTransfers() {
        let count = TransferLibraryPresentation.needsAttentionCount(
            states: [.interrupted, .completed, .failed, .interrupted, .issues, .cancelled, .queued]
        )
        #expect(count == 3)
        #expect(TransferLibraryPresentation.bannerTitle(needsAttentionCount: count) == "3 transfers need attention — review in History")
        #expect(TransferLibraryPresentation.bannerTitle(needsAttentionCount: 1) == "Transfer needs attention — review in History")
    }

    /// Plant: in `bannerTitle(needsAttentionCount:)`, change `case ..<1: return nil`
    /// to `case ..<0: return nil`.
    @Test func noBannerWhenNothingIsInterrupted() {
        let count = TransferLibraryPresentation.needsAttentionCount(states: [.completed, .issues, .cancelled])
        #expect(count == 0)
        #expect(TransferLibraryPresentation.bannerTitle(needsAttentionCount: count) == nil)
    }

    @Test func interruptedNoticeUsesTheLatestUndismissedRecord() {
        let older = PresentationTestSupport.record(state: .interrupted, createdAt: .distantPast)
        let latest = PresentationTestSupport.record(state: .interrupted, createdAt: .distantFuture)

        let notice = TransferLibraryPresentation.attentionNotice(
            records: [older, latest], isTransferRunning: false, dismissedIDs: []
        )
        #expect(notice?.recordID == latest.id)
        #expect(notice?.title == "A previous transfer was interrupted.")
        #expect(notice?.detail == "Do not erase the card.")
        #expect(TransferLibraryPresentation.attentionNotice(
            records: [older, latest], isTransferRunning: true, dismissedIDs: []
        ) == nil)
        #expect(TransferLibraryPresentation.attentionNotice(
            records: [latest], isTransferRunning: false, dismissedIDs: [latest.id]
        ) == nil)
    }

    @Test func queuePauseBannerSuppressesOnlyItsOwnHistoryAnnouncement() {
        let paused = PresentationTestSupport.record(state: .interrupted, createdAt: .distantFuture)
        let other = PresentationTestSupport.record(state: .failed, createdAt: .distantPast)
        let suppressed = Set([paused.id])

        let notice = TransferLibraryPresentation.attentionNotice(
            records: [other, paused], isTransferRunning: false,
            dismissedIDs: [], suppressedIDs: suppressed
        )
        #expect(notice?.recordID == other.id)
        #expect(TransferLibraryPresentation.needsAttentionCount([other, paused], excluding: suppressed) == 1)
        #expect(TransferLibraryPresentation.attentionNotice(
            records: [paused], isTransferRunning: false,
            dismissedIDs: [], suppressedIDs: suppressed
        ) == nil)
    }

    @Test func failedTransferKeepsACalmVisibleNotice() {
        let failed = PresentationTestSupport.record(state: .failed)
        let notice = TransferLibraryPresentation.attentionNotice(
            records: [failed], isTransferRunning: false, dismissedIDs: []
        )
        #expect(notice?.recordID == failed.id)
        #expect(notice?.title == "A previous transfer failed.")
        #expect(notice?.detail == "Do not erase the card.")
        #expect(notice?.tint == .red)
    }

    @Test func reviewTargetUsesTheRequestedVisibleStableID() {
        let older = PresentationTestSupport.record(state: .interrupted, createdAt: .distantPast)
        let newer = PresentationTestSupport.record(state: .completed, createdAt: .distantFuture)
        let visible = TransferLibraryPresentation.visibleRecords([newer, older], showHistory: true, search: "")
        #expect(TransferLibraryPresentation.reviewTargetRecordID(requested: older.id, visibleRecords: visible) == older.id)
        #expect(TransferLibraryPresentation.reviewTargetRecordID(requested: UUID(), visibleRecords: visible) == nil)
    }

    // MARK: - Tab counts

    /// The Queue/History segmented control's counts (UI plan step: compact
    /// rows). Queue contains only waiting and running work; History contains
    /// every finished attempt.
    @Test func tabCountsSplitQueueFromHistory() {
        let states: [LocalTransferState] = [.queued, .running, .interrupted, .completed, .issues, .failed, .cancelled]
        let records = states.map { PresentationTestSupport.record(state: $0) }
        let counts = TransferLibraryPresentation.tabCounts(records)
        #expect(counts.history == 5)
        #expect(counts.queue == 2)
        #expect(TransferLibraryPresentation.isVisible(state: .issues, showHistory: true))
        #expect(!TransferLibraryPresentation.isVisible(state: .issues, showHistory: false))
    }

    // MARK: - Recent transfers

    @Test func recentTransfersExcludeQueuedAndRunningBeforeLimiting() {
        let states: [LocalTransferState] = [.completed, .interrupted, .issues, .cancelled, .queued, .running]
        let records = states.enumerated().map { index, state in
            PresentationTestSupport.record(state: state, createdAt: Date(timeIntervalSince1970: Double(index)))
        }
        let recent = TransferLibraryPresentation.recent(records, limit: 3)
        #expect(recent.map(\.id) == [records[3].id, records[2].id, records[1].id])
    }

    @Test func recentTransfersSortUnorderedHistoryNewestFirst() {
        let oldest = PresentationTestSupport.record(state: .completed, createdAt: Date(timeIntervalSince1970: 1))
        let newest = PresentationTestSupport.record(state: .issues, createdAt: Date(timeIntervalSince1970: 3))
        let middle = PresentationTestSupport.record(state: .interrupted, createdAt: Date(timeIntervalSince1970: 2))
        let recent = TransferLibraryPresentation.recent([middle, oldest, newest], limit: 10)
        #expect(recent.map(\.id) == [newest.id, middle.id, oldest.id])
        #expect(TransferLibraryPresentation.recent([oldest, newest, middle], limit: 1).map(\.id) == [newest.id])
    }

    @Test func recentTransfersHandleEmptyHistoryAndNonpositiveLimits() {
        #expect(TransferLibraryPresentation.recent([], limit: 3).isEmpty)
        let records = [PresentationTestSupport.record(state: .completed)]
        #expect(TransferLibraryPresentation.recent(records, limit: 0).isEmpty)
        #expect(TransferLibraryPresentation.recent(records, limit: -1).isEmpty)
        let active = [LocalTransferState.queued, .running].map { PresentationTestSupport.record(state: $0) }
        #expect(TransferLibraryPresentation.recent(active, limit: 3).isEmpty)
    }

    // MARK: - Detail line

    /// Plant: in `detailLine(destinationCount:fileCount:)`, change
    /// `destinationCount == 1 ? "1 backup" : "\(destinationCount) backups"` to
    /// always return `"\(destinationCount) backups"`.
    /// Plant: return `record.results.count` from `fileCount(for:)`; a card
    /// copied to two destinations then shows twice its files.
    @Test func fileCountIsCardFilesNotResultRows() {
        var record = PresentationTestSupport.record(state: .completed)
        let a = URL(fileURLWithPath: "/Volumes/A"), b = URL(fileURLWithPath: "/Volumes/B")
        record.results = [
            PresentationTestSupport.row(.verified, destination: a),
            PresentationTestSupport.row(.verified, destination: b)
        ]
        #expect(TransferLibraryPresentation.fileCount(for: record) == 1)
    }

    @Test func fileCountOmitsAppleDoubleEvenWhenSelectedFilesAreUnverified() {
        var record = PresentationTestSupport.record(state: .issues)
        let destination = record.destinations[0].url
        record.results = [
            ResultRow(path: "/Card/A.mov", status: ResultOutcome.failed.statusText, size: 1, checksum: nil, destination: "backup", destinationPath: destination.appendingPathComponent("A.mov").path),
            ResultRow(path: "/Card/._A.mov", status: ResultOutcome.excludedAppleDouble.statusText, size: 1, checksum: nil, destination: "backup", destinationPath: destination.appendingPathComponent("._A.mov").path)
        ]
        #expect(TransferLibraryPresentation.fileCount(for: record) == 1)
        #expect(TransferLibraryPresentation.rowPresentation(for: record, in: [record]).detailLine == "1 destination · 1 file")
    }

    @Test func historyNamesRecordedTargetsWithoutCountingThemAsIndependentCopies() {
        #expect(TransferLibraryPresentation.destinationNames(["A", "A", "B"]) == "A + B")
        #expect(TransferLibraryPresentation.destinationNames(["A", "B", "C", "D"]) == "A + B + C + …")
        #expect(TransferLibraryPresentation.destinationNames([" "]) == nil)
        var record = PresentationTestSupport.record(state: .interrupted)
        record.destinations.append(record.destinations[0])
        let row = TransferLibraryPresentation.rowPresentation(for: record, in: [record])
        #expect(row.destinationNames == (record.destinations[0].displayName ?? record.destinations[0].url.lastPathComponent))
        #expect(row.detailLine.hasPrefix("2 destinations"))
        #expect(row.stateLabel.historyTitle == "Interrupted")
    }

    @Test func detailLineSingularizesOneBackupAndOneFile() {
        #expect(TransferLibraryPresentation.detailLine(destinationCount: 1, fileCount: 1) == "1 destination · 1 file")
        #expect(TransferLibraryPresentation.detailLine(destinationCount: 2, fileCount: 128) == "2 destinations · 128 files")
    }

    /// The combined row presentation must match the separate label/detail
    /// computations for every state, so sharing one verified-evidence scan
    /// cannot drift a collapsed row's verdict or file count.
    @Test func rowPresentationMatchesSeparateLabelAndDetailComputations() {
        for state in allStates {
            var record = PresentationTestSupport.record(state: state)
            let destination = record.destinations[0].url
            record.results = [
                PresentationTestSupport.row(.verified, destination: destination),
                PresentationTestSupport.row(.excludedAppleDouble, destination: destination)
            ]
            let combined = TransferLibraryPresentation.rowPresentation(for: record, in: [record])
            #expect(combined.stateLabel == TransferLibraryPresentation.stateLabel(for: record, in: [record]))
            #expect(combined.detailLine == TransferLibraryPresentation.detailLine(
                destinationCount: record.destinations.count,
                fileCount: TransferLibraryPresentation.fileCount(for: record)))
        }
    }
}

/// Shared minimal fixtures for these tests.
private enum PresentationTestSupport {
    static func row(_ outcome: ResultOutcome, destination: URL? = nil) -> ResultRow {
        ResultRow(
            path: "/Card/A001.mov",
            status: outcome.statusText,
            size: 10,
            checksum: outcome == .verified ? "abc" : nil,
            destination: "Backup",
            destinationPath: destination?.appendingPathComponent("A001.mov").path
        )
    }

    static func clipRow(
        path: String,
        destination: String,
        outcome: ResultOutcome = .verified
    ) -> ResultRow {
        ResultRow(
            path: path,
            status: outcome.statusText,
            size: 10,
            checksum: outcome == .verified ? "abc" : nil,
            destination: destination
        )
    }

    static func recordWithRows(_ rows: [ResultRow]) -> LocalTransferRecord {
        var record = record(state: .completed)
        record.results = rows
        return record
    }

    static func record(
        state: LocalTransferState,
        createdAt: Date = Date(),
        verificationMode: VerificationMode = .standard
    ) -> LocalTransferRecord {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try! LocalTransferResource(url: root)
        var record = LocalTransferRecord(
            id: UUID(), createdAt: createdAt, source: source, destinations: [source],
            verificationMode: verificationMode, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: true, projectID: nil
        )
        record.state = state
        record.plannedFileCounts = [1]
        return record
    }
}
