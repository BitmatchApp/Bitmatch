import Foundation
import Combine
import Testing
@testable import BitMatch
import BitMatchEngine

/// UI plan step 4.9: one progress screen on Mac, iPad and iPhone. Each test
/// names the one-line production change ("Plant:") that must turn it red.
@MainActor
struct TransferProgressPresentationTests {
    @Test func idleTimerNeedsActualWorkAndLeavesControlsAlone() {
        let p = OperationProgress(overallProgress: 0.25, currentFile: "DCIM/a.mov", filesProcessed: 1,
                                  totalFiles: 4, currentStage: .copying, speed: 100)
        let repeated = OperationProgress(overallProgress: 0.25, currentFile: "DCIM/b.mov", filesProcessed: 1,
                                         totalFiles: 4, currentStage: .copying, speed: 0)
        var tracker = TransferActivityTracker()
        tracker.observe(p, after: nil, now: 100)
        tracker.observe(repeated, after: p, now: 129)
        #expect(tracker.delay(at: 129) == 1)
        #expect(tracker.delay(at: 130) == 0)
        let view = TransferProgressPresentation.make(state: .copying, isRunning: true, progress: repeated,
            waitingForProgress: true, sourceName: "A001", destinations: [], speed: "40 MB/s",
            timeRemaining: "2 min", elapsed: nil, issueCount: 0, device: .mac(isLaptop: false))
        #expect(view.speed == nil && view.timeRemaining == nil)
        #expect(view.accessibilityValue.contains("30 seconds"))
        #expect(view.issueLine == nil && view.controls.canPause && view.controls.canCancel)
        let remote = MacRemoteStation.remoteProgressDisplay(view)
        #expect(remote.speed == nil && remote.timeRemaining == nil)
        #expect(remote.issue == view.detail)
        let withErrors = TransferProgressPresentation.make(state: .copying, isRunning: true, progress: repeated,
            waitingForProgress: true, sourceName: "A001", destinations: [], speed: nil,
            timeRemaining: nil, elapsed: nil, issueCount: 2, device: .mac(isLaptop: false))
        let notices = MacRemoteStation.remoteProgressDisplay(withErrors).issue
        #expect(notices?.contains("30 seconds") == true)
        #expect(notices?.contains(withErrors.issueLine ?? "missing") == true)
        let sample = DestinationIOProgress(writtenBytes: 0, readbackBytes: 1, writeBytesPerSecond: nil,
            readbackBytesPerSecond: nil, writeRateWindowStartUptime: nil, readbackRateWindowStartUptime: nil,
            lastWriteUptime: nil, lastReadbackUptime: 131)
        tracker.observe(TransferIOProgress(sequence: 1, destinations: [sample]), floor: 100, now: 132)
        #expect(tracker.delay(at: 132) == 29)
        tracker.observe(nil, after: p, now: 133)
        #expect(tracker.delay(at: 200) == nil)
    }

    @Test func slowdownRequiresSustainedMeasuredWorkOnTheSameBackup() throws {
        let p = OperationProgress(overallProgress: 0.25, currentFile: "DCIM/a.mov", filesProcessed: 1,
                                  totalFiles: 4, currentStage: .copying, speed: 100)
        var tracker = TransferActivityTracker()
        tracker.observe(p, after: nil, now: 100)
        func sample(_ time: TimeInterval, _ rate: Double) -> DestinationIOProgress {
            DestinationIOProgress(writtenBytes: Int64(time) * 1000, readbackBytes: 0, writeBytesPerSecond: rate,
                readbackBytesPerSecond: nil, writeRateWindowStartUptime: time - 0.5,
                readbackRateWindowStartUptime: nil, lastWriteUptime: time, lastReadbackUptime: nil)
        }
        for tick in 101...122 {
            let t = Double(tick)
            let update = TransferIOProgress(sequence: UInt64(tick), destinations: [
                sample(t, 20_000_000), sample(t, tick < 112 ? 120_000_000 : 20_000_000)])
            tracker.observe(update, floor: 100, now: t)
            if tick < 122 { #expect(tracker.slowerWrites.isEmpty) }
        }
        #expect(tracker.slowerWrites == [1])
        let rows = TransferProgressPresentation.rows(destinations: [URL(fileURLWithPath: "/A")],
            progress: p, ioProgress: .init(sequence: 123, destinations: [sample(122, 20_000_000)]),
            nowUptime: 122, phase: .copying, slowerWrites: [0])
        let row = try #require(rows.first)
        #expect(row.writeDetail(nowUptime: 122)?.contains("Slower") == true)
        #expect(row.writeDetail(nowUptime: 130)?.contains("Slower") == false)
        tracker.observe(.init(sequence: 124, destinations: [sample(123, 20_000_000), sample(123, 115_000_000)]),
                        floor: 100, now: 123)
        #expect(tracker.slowerWrites.isEmpty)
        tracker.observe(.init(sequence: 125, destinations: [sample(152, 10_000_000), sample(152, 10_000_000)]),
                        floor: 150, now: 152)
        #expect(tracker.slowerWrites.isEmpty)
    }

    @Test func generatedCardIdentifierDoesNotDominateTheProgressTitle() {
        let full = "bitmatch_stress_src_7A63FAD7-6322-493D-80F3-5CACE6A9048D"
        #expect(TransferProgressPresentation.compactSourceName(full) == "bitmatch_stress_src")
        #expect(TransferProgressPresentation.compactSourceName("A001_CAMERA") == "A001_CAMERA")
        #expect(TransferProgressPresentation.compactSourceName("Camera A.002") == "Camera A.002")
        let long = TransferProgressPresentation.compactSourceName("Production_A_Camera_Long_Unit_Name.002")
        #expect(long.count == 32)
        #expect(long.hasPrefix("Production_A"))
        #expect(long.hasSuffix(".002"))
    }

    @Test func tinyOrInvalidRatesNeverPresentAsZeroMegabytesOrTrap() {
        let slow = TransferProgressPresentation.measuredSpeedText(bytesPerSecond: 41_000)
        #expect(slow == ByteCountFormatter.string(fromByteCount: 41_000, countStyle: .decimal) + "/s")
        #expect(TransferProgressPresentation.measuredSpeedText(bytesPerSecond: 0.3) == "<1 byte/s")
        for invalid in [0, -1, Double.infinity, .nan, .greatestFiniteMagnitude] {
            #expect(TransferProgressPresentation.measuredSpeedText(bytesPerSecond: invalid) == nil)
        }
    }

    @Test func repeatedDriveNamesKeepSetupOrderAndDoNotReplaceTheActualPaths() {
        let urls = ["/fixture/A/Backup", "/Volumes/Desk", "/fixture/B/Backup"].map { URL(fileURLWithPath: $0) }
        let live = TransferProgressPresentation.make(state: .inProgress, isRunning: true,
            progress: nil, sourceName: nil, destinations: urls, destinationNames: ["Shuttle", "", "shuttle "],
            speed: nil, timeRemaining: nil, elapsed: nil, issueCount: 0, device: .mac(isLaptop: false))
        #expect(live.destinationNames == ["Backup 1 · Shuttle", "Desk", "Backup 3 · shuttle"])
        #expect(live.destinationNames == live.destinations.map(\.name))
        #expect(live.destinations.map(\.helpPath) == urls.map(\.path))
    }

    private let primary = URL(fileURLWithPath: "/Volumes/Primary", isDirectory: true)
    private let secondary = URL(fileURLWithPath: "/Volumes/Secondary", isDirectory: true)

    private func progress(
        stage: ProgressStage,
        overall: Double,
        files: Int = 3,
        total: Int = 8,
        totals: [Int]? = nil,
        completed: [Int]? = nil,
        bytes: Int64? = nil,
        totalBytes: Int64? = nil
    ) -> OperationProgress {
        OperationProgress(
            overallProgress: overall,
            currentFile: "A001.MOV",
            filesProcessed: files,
            totalFiles: total,
            currentStage: stage,
            speed: nil,
            elapsedTime: nil,
            averageSpeed: nil,
            peakSpeed: nil,
            bytesProcessed: bytes,
            totalBytes: totalBytes,
            stageProgress: nil,
            reusedCopies: nil,
            perDestinationTotals: totals,
            perDestinationCompleted: completed
        )
    }

    private func make(
        state: OperationState,
        isRunning: Bool = true,
        progress: OperationProgress?,
        ioProgress: TransferIOProgress? = nil,
        destinations: [URL]? = nil,
        speed: String? = "90 MB/s",
        timeRemaining: String? = "3 min"
    ) -> TransferProgressPresentation {
        TransferProgressPresentation.make(
            state: state,
            isRunning: isRunning,
            progress: progress,
            ioProgress: ioProgress,
            sourceName: "A001",
            destinations: destinations ?? [primary, secondary],
            speed: speed,
            timeRemaining: timeRemaining,
            elapsed: nil,
            issueCount: 0,
            device: .mac(isLaptop: false)
        )
    }

    /// A closed lid puts a laptop to sleep whatever the app holds.
    /// Plant: in `notes(for:)`, leave out "Keep the lid open."
    @Test func onlyALaptopIsToldToKeepTheLidOpen() {
        #expect(TransferProgressPresentation.notes(for: .mac(isLaptop: true)).map(\.text)
            == ["This Mac won’t fall asleep during this transfer. Keep the lid open."])
        #expect(TransferProgressPresentation.notes(for: .mac(isLaptop: false)).map(\.text)
            == ["This Mac won’t fall asleep during this transfer."])
    }

    /// Plant: in `TransferProgressPresentation.rows`, ignore
    /// `perDestinationFailed`.
    @Test func aBackupThatFailedCompletelyIsNotShownAsVerifying() {
        func rows(failed: [Int]?) -> [DestinationProgressRow] {
            make(state: .inProgress, progress: OperationProgress(
                overallProgress: 0.6, currentFile: nil, filesProcessed: 1000, totalFiles: 1000,
                currentStage: .verifying, speed: nil, elapsedTime: nil, averageSpeed: nil, peakSpeed: nil,
                bytesProcessed: nil, totalBytes: nil, perDestinationTotals: [500, 500],
                perDestinationCompleted: [500, 500], perDestinationProgress: [0.6, 0.6],
                perDestinationFailed: failed
            )).destinations
        }
        let lost = rows(failed: [0, 500])
        #expect(lost.map(\.stateLabel) == ["Verifying", "Problem"])
        #expect(lost[0].countText == "500 of 500")
        #expect(lost[1].countText == nil && lost[1].fraction == nil)
        // Some files are still being verified there.
        #expect(rows(failed: [0, 499]).map(\.stateLabel) == ["Verifying", "Verifying"])
        #expect(rows(failed: nil).map(\.stateLabel) == ["Verifying", "Verifying"])
    }

    /// The state stays `.inProgress` for the whole run; the stage comes from
    /// the engine, so a copy in progress is never "Preparing" with no bar.
    /// Plant: in `TransferProgressPresentation.phase`, add
    /// `if state == .inProgress { return .preparing }` before `switch stage`
    /// (the old Mac `TransferQueueView` mapping).
    @Test func runningCopyShowsBar() {
        let p = make(state: .inProgress, progress: progress(stage: .copying, overall: 0.25))

        #expect(p.phase == .copying)
        #expect(p.title == "Copying")
        #expect(p.title != "Preparing")
        #expect((p.fraction ?? 0) > 0)
        #expect(p.percentText == "25%")
        #expect(p.controls.canPause)
        #expect(p.displayHeading == "Copying A001")
        #expect(p.countText == "3 of 8")
    }

    @Test func finishedFileWorkDoesNotShowCompletedTransferBeforeJournalSettles() {
        let p = make(state: .inProgress, progress: progress(stage: .completed, overall: 1))

        #expect(p.phase == .finishing)
        #expect(p.title == "Finishing")
        #expect(p.fraction == 0.99)
        #expect(p.percentText == "99%")
        #expect(p.accessibilityValue.contains("Finishing, 99%"))
        #expect(p.tone != .attention)
    }

    /// Plant: make phaseDetail return nil, or stop suppressing the synthetic
    /// ASC MHL stage message in currentFile.
    @Test func mhlProgressExplainsTheReadWithoutInventingACurrentMediaFile() {
        let update = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 1_024,
            totalBytes: 4_096, filesProcessed: 1, totalFiles: 3, published: false))
        let p = make(state: .inProgress, progress: update)

        #expect(p.title == "Creating ASC MHL")
        #expect(p.destinations.allSatisfy { $0.state == .resultPending })
        #expect(p.phaseDetail == "Checking destination media and saving handoff records. Keep source media intact.")
        #expect(p.currentFile == nil)
        #expect(p.phase == .writingReports)
        #expect(p.fraction == 0.25)
        #expect(p.controls.canCancel)
        #expect(!p.controls.canPause)
        #expect(!p.controls.canResume)
        #expect(p.controls.primary == nil)
        #expect(p.displayHeading == "Creating ASC MHL for A001")
        #expect(p.fullHeading == "Creating ASC MHL for A001")
    }

    /// Plant: let canPause return state.canPause without checking the stage.
    /// Report generation and final settlement cannot pause the drained copy.
    @Test(arguments: [ProgressStage.generating, .completed])
    func handoffAndFinishingOfferCancelWithoutPause(stage: ProgressStage) {
        let p = make(state: .verifying, progress: progress(stage: stage, overall: 1))

        #expect(!p.controls.canPause)
        #expect(!p.controls.canResume)
        #expect(p.controls.primary == nil)
        #expect(p.controls.canCancel)
    }

    /// Plant: exclude .verifying along with the handoff stages in canPause.
    @Test(arguments: [ProgressStage.copying, .verifying])
    func mediaWorkKeepsPauseAvailable(stage: ProgressStage) {
        let p = make(state: .inProgress, progress: progress(stage: stage, overall: 0.5))

        #expect(p.controls.canPause)
        #expect(p.controls.primary == .pause)
        #expect(p.controls.canCancel)
    }

    /// Plant: return detail unconditionally from phaseDetail.
    /// Regular progress keeps the destination/elapsed subtitle and real file
    /// name, without an additional generic explanation.
    @Test(arguments: [ProgressStage.copying, .verifying, .generating, .completed])
    func ordinaryProgressDoesNotGainAnExtraPhaseExplanation(stage: ProgressStage) {
        let p = make(state: .inProgress, progress: progress(stage: stage, overall: 0.5))

        #expect(p.phaseDetail == nil)
        #expect(p.currentFile == "A001.MOV")
    }

    /// Plant: let the MHL flag override the paused title/detail, or show its
    /// phaseDetail despite pause. A retained tick must not hide why work stopped.
    @Test func pausedMHLKeepsThePauseReasonInsteadOfClaimingActiveWork() {
        let update = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 1_024,
            totalBytes: 4_096, filesProcessed: 1, totalFiles: 3, published: false))
        let p = make(state: .paused(PauseInfo(pausedAt: Date(), currentFile: nil,
            filesProcessed: 1, totalFiles: 3, bytesProcessed: 1_024, reason: .lowBattery)),
            progress: update)

        #expect(p.title == "Paused")
        #expect(p.detail?.contains("battery") == true)
        #expect(p.phaseDetail == nil)
        #expect(p.currentFile == nil)
        #expect(p.controls.canResume)
        #expect(p.controls.primary == .resume)
    }

    /// Plant: derive the MHL explanation solely from the retained progress
    /// flag, ignoring the current running state.
    @Test func completedAttemptDoesNotKeepAnActiveMHLExplanation() {
        let update = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 4_096,
            totalBytes: 4_096, filesProcessed: 3, totalFiles: 3, published: true))
        let p = make(state: .completed(OperationCompletionInfo(success: true, message: "Done")),
            isRunning: false, progress: update)

        #expect(p.phaseDetail == nil)
        #expect(p.title != "Creating ASC MHL")
        #expect(!p.controls.canCancel)
    }

    /// Plant: in `TransferProgressPresentation.make`, pass
    /// `canCancel: true` to `ProgressControls`.
    @Test func cancelUnavailableWhenIdle() {
        let idle = make(state: .notStarted, isRunning: false, progress: nil)
        let finished = make(
            state: .completed(OperationCompletionInfo(success: true, message: "Done")),
            isRunning: false,
            progress: nil
        )
        let running = make(state: .inProgress, progress: progress(stage: .copying, overall: 0.1))

        #expect(!idle.controls.canCancel)
        #expect(!finished.controls.canCancel)
        #expect(running.controls.canCancel)
    }

    /// Each backup shows its own copied fraction, never the overall one.
    /// Plant: in `TransferProgressPresentation.rows`, set
    /// `fraction = progress?.overallProgress` instead of `done / total`.
    @Test func destinationRowsUseOwnCounts() {
        let p = make(
            state: .inProgress,
            progress: progress(stage: .copying, overall: 0.4, totals: [4, 4], completed: [4, 1])
        )

        #expect(p.destinations.count == 2)
        #expect(p.destinations[0].fraction == 1.0)
        #expect(p.destinations[1].fraction == 0.25)
        #expect(p.destinations[0].countText == "4 of 4")
        #expect(p.destinations[1].state == .copying)
        #expect(p.destinations.map(\.name) == ["Primary", "Secondary"])
    }

    @Test func destinationRowsKeepWriteAndReadbackMeasurementsSeparate() {
        let sample = TransferIOProgress(sequence: 2, destinations: [
            DestinationIOProgress(
                writtenBytes: 8_000_000, readbackBytes: 4_000_000,
                writeBytesPerSecond: 16_000_000, readbackBytesPerSecond: 8_000_000,
                writeRateWindowStartUptime: 99.5, readbackRateWindowStartUptime: 99.5,
                lastWriteUptime: 100, lastReadbackUptime: 100),
            DestinationIOProgress(
                writtenBytes: 0, readbackBytes: 0,
                writeBytesPerSecond: nil, readbackBytesPerSecond: nil,
                writeRateWindowStartUptime: nil, readbackRateWindowStartUptime: nil,
                lastWriteUptime: nil, lastReadbackUptime: nil)
        ])
        let p = make(state: .inProgress,
                     progress: progress(stage: .copying, overall: 0.25, totals: [2, 2], completed: [1, 0]),
                     ioProgress: sample)
        let first = p.destinations[0]
        #expect(first.writeDetail(nowUptime: 100.5)?.contains("/s") == true)
        #expect(first.readbackDetail(nowUptime: 100.5)?.contains("/s") == true)
        #expect(first.writeDetail(nowUptime: 100.5) != first.readbackDetail(nowUptime: 100.5))
        #expect(first.writeDetail(nowUptime: 103)?.contains("/s") == false)
        #expect(p.destinations[1].writeDetail(nowUptime: 100.5) == nil)
        #expect(p.destinations[1].readbackDetail(nowUptime: 100.5) == nil)

        // Completed counts include failed files. A destination that has
        // processed every file must not keep advertising a live write rate.
        let processed = make(
            state: .inProgress,
            progress: progress(stage: .copying, overall: 0.5, totals: [1, 1], completed: [1, 1]),
            ioProgress: sample
        )
        #expect(processed.destinations[0].stateLabel == "Processed")
        #expect(processed.destinations[0].writeDetail(nowUptime: 100.5)?.contains("/s") == false)

        let paused = TransferProgressPresentation.rows(
            destinations: [primary, secondary], progress: nil,
            ioProgress: sample, phase: .paused
        )
        #expect(paused[0].writeDetail(nowUptime: 100.5)?.contains("/s") == false)
        let resumed = TransferProgressPresentation.rows(
            destinations: [primary, secondary], progress: nil,
            ioProgress: sample, minimumRateUptime: 101, phase: .copying
        )
        #expect(resumed[0].writeDetail(nowUptime: 101.5)?.contains("/s") == false)
        let report = TransferProgressPresentation.rows(
            destinations: [primary, secondary], progress: nil,
            ioProgress: sample, phase: .writingReports
        )
        #expect(report[0].io == nil)
    }

    @Test func firstLargeClipShowsActiveDestinationBeforeAnyFileCompletes() {
        let sample = TransferIOProgress(sequence: 1, destinations: [
            DestinationIOProgress(
                writtenBytes: 8_000_000, readbackBytes: 0,
                writeBytesPerSecond: 16_000_000, readbackBytesPerSecond: nil,
                writeRateWindowStartUptime: 99.5, readbackRateWindowStartUptime: nil,
                lastWriteUptime: 100, lastReadbackUptime: nil)
        ])
        let active = TransferProgressPresentation.rows(
            destinations: [primary],
            progress: progress(stage: .copying, overall: 0, files: 0, total: 1,
                               totals: [1], completed: [0]),
            ioProgress: sample, nowUptime: 100.5, phase: .copying
        )
        #expect(active[0].countText == "0 of 1")
        #expect(active[0].stateLabel == "Copying")
        #expect(active[0].writeDetail(nowUptime: 100.5)?.contains("/s") == true)

        let stale = TransferProgressPresentation.rows(
            destinations: [primary],
            progress: progress(stage: .copying, overall: 0, files: 0, total: 1,
                               totals: [1], completed: [0]),
            ioProgress: sample, nowUptime: 103, phase: .copying
        )
        #expect(stale[0].stateLabel == "Waiting")
        #expect(stale[0].writeDetail(nowUptime: 103)?.contains("/s") == false)
    }

    @Test func firstResumedSampleCannotReusePrePauseRateWindow() {
        let mixed = TransferIOProgress(sequence: 2, destinations: [
            DestinationIOProgress(
                writtenBytes: 12_000_000, readbackBytes: 0,
                writeBytesPerSecond: 20_000_000, readbackBytesPerSecond: nil,
                writeRateWindowStartUptime: 99.5, readbackRateWindowStartUptime: nil,
                lastWriteUptime: 101.3, lastReadbackUptime: nil)
        ])
        let rows = TransferProgressPresentation.rows(
            destinations: [primary], progress: nil, ioProgress: mixed,
            minimumRateUptime: 101, nowUptime: 101.5, phase: .copying
        )
        #expect(rows[0].stateLabel == "Copying")
        #expect(rows[0].writeDetail(nowUptime: 101.5)?.contains("/s") == false)
        #expect(rows[0].writeDetail(nowUptime: 101.5)?.contains("Written") == true)
    }

    @Test func destinationRowsReusePrecomputedVolumeNames() {
        let internalFolder = URL(fileURLWithPath: "/Users/mike/Backups/Project", isDirectory: true)
        let rows = TransferProgressPresentation.rows(
            destinations: [internalFolder],
            destinationNames: ["Macintosh HD"],
            progress: nil,
            phase: .preparing
        )

        #expect(rows.map(\.name) == ["Macintosh HD"])
    }

    @Test func fileCountsUseGroupedDigits() {
        let p = make(
            state: .inProgress,
            progress: progress(stage: .copying, overall: 0.2, files: 1_369, total: 8_070)
        )

        #expect(p.countText == "1,369 of 8,070")
    }

    @Test func destinationRowsNameTheDriveAndKeepTheFullPathSecondary() {
        let folder = URL(fileURLWithPath: "/Volumes/Samsung T7/Jobs/Smith", isDirectory: true)
        let p = make(
            state: .inProgress,
            progress: progress(stage: .copying, overall: 0.25, totals: [8], completed: [2]),
            destinations: [folder]
        )

        #expect(p.destinations.first?.name == "Samsung T7")
        #expect(p.destinations.first?.path == "/Volumes/Samsung T7/Jobs/Smith")
        #expect(p.destinations.first?.helpPath == folder.path)
    }

    /// Audit C1: a fully processed backup is "Processed", then "Verifying", and
    /// never "Done" or a verdict while the run is still going.
    /// Plant: in `TransferProgressPresentation.rows`, replace
    /// `state = phase == .verifying ? .verifying : .copied` with `state = .copied`.
    @Test func copiedBackupIsNotAVerdict() {
        let copying = make(
            state: .inProgress,
            progress: progress(stage: .copying, overall: 0.5, totals: [4, 4], completed: [4, 4])
        )
        let verifying = make(
            state: .inProgress,
            progress: progress(stage: .verifying, overall: 0.75, totals: [4, 4], completed: [4, 4])
        )

        #expect(copying.destinations.allSatisfy { $0.state == .copied && $0.stateLabel == "Processed" })
        #expect(verifying.destinations.allSatisfy { $0.state == .verifying && $0.stateLabel == "Verifying" })
        #expect(verifying.destinations.allSatisfy { !$0.symbol.contains("checkmark") })
    }

    /// The time left is measured from copying, so it goes once every file is
    /// copied. The iPad called the last checks "<1 min left to copy".
    /// Plant: in `TransferProgressPresentation.make`, set `copyingIsDone` to false.
    @Test func copyTimeLeftEndsWhenOnlyCheckingIsLeft() {
        func timeLeft(files: Int) -> String? {
            make(state: .inProgress, progress: progress(stage: .verifying, overall: 0.75, files: files)).timeRemaining
        }
        #expect(timeLeft(files: 8) == nil)
        #expect(timeLeft(files: 7) == "3 min")
    }

    /// Paused: Resume is the next step, and speed and time left are hidden.
    /// Plant: in `TransferProgressPresentation.make`, pass `speed: speed`
    /// instead of `speed: isPaused ? nil : speed`.
    @Test func pausedOffersResumeWithoutSpeed() {
        let paused = make(
            state: .paused(PauseInfo(
                pausedAt: Date(), currentFile: nil, filesProcessed: 3, totalFiles: 8,
                bytesProcessed: 0, reason: .lowBattery
            )),
            progress: progress(stage: .copying, overall: 0.2, totals: [4, 4], completed: [4, 1])
        )

        #expect(paused.phase == .paused)
        #expect(paused.destinations.map(\.stateLabel) == ["Processed", "Paused"])
        #expect(paused.tone == .paused)
        #expect(paused.controls.primary == .resume)
        #expect(paused.speed == nil)
        #expect(paused.timeRemaining == nil)
        #expect(paused.detail?.contains("battery") == true)
    }

    /// Speed leaves out paused time (one method on every platform).
    /// Plant: make `ProgressPresentationModel.noteResumed()` return at once
    /// (speed is then divided by wall-clock time, pause included).
    @Test func speedExcludesPausedTime() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setFileCountTotal(100)

        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(10_000_000)
        model.notePaused()
        now = now.addingTimeInterval(600)
        model.noteResumed()
        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(10_000_000)

        let rate = model.averageBytesPerSecond ?? 0
        #expect(rate > 9_000_000)
        #expect(rate < 11_000_000)
    }

    // MARK: Time left from observed copy speed (thesis decision, step 5)

    /// Plant: ignore mixedFileEstimate and always divide remaining bytes by rate.
    @Test func learnsPerFileDelayOnlyFromConsistentMixedWork() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        // Seven equal-byte intervals, then 100 MB of small files. 10 MB/s
        // + 50 ms per file. First interval is preparation and excluded.
        model.setFileCountTotal(1 + 3 * 11 + 100)
        model.setPlannedTotalBytes(170_000_000)
        for count in [1, 1, 10, 1, 10, 1, 10] {
            model.fileCountCompleted += count
            now.addTimeInterval(1 + 0.05 * Double(count))
            model.updateBytesProcessed(10_000_000)
        }
        #expect(abs((model.measuredSecondsRemaining ?? 0) - 15) < 0.001)
        model.notePaused()
        now.addTimeInterval(600)
        model.noteResumed()
        #expect(abs((model.measuredSecondsRemaining ?? 0) - 15) < 0.001)
        model.setReusedFileCopies(1)
        #expect(abs((model.measuredSecondsRemaining ?? 0) - 12.75) < 0.001)
        model.reset()
        #expect(model.measuredSecondsRemaining == nil)
    }

    @Test func longCompletedClipsStillTeachTheRate() {
        for seconds in [10.0, 16.0, 45.0] {
            var now = Date(timeIntervalSince1970: 1_000)
            let model = ProgressPresentationModel(clock: { now })
            model.reset()
            model.setPlannedTotalBytes(4_000_000_000)
            for _ in 0..<3 {
                now.addTimeInterval(seconds)
                model.fileCountCompleted += 1
                model.updateBytesProcessed(1_000_000_000)
            }
            #expect(abs((model.measuredSecondsRemaining ?? 0) - seconds) < 0.01)
            #expect(model.formattedAverageDataRate != TransferProgressPresentation.estimating)
        }
    }

    @Test func longGapRequiresNewTimingSamples() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setPlannedTotalBytes(1_000_000)
        for _ in 0..<5 {
            now.addTimeInterval(1)
            model.updateBytesProcessed(10_000)
        }
        #expect(model.measuredSecondsRemaining == 95)
        now.addTimeInterval(30)
        model.updateBytesProcessed(10_000)
        #expect(model.measuredSecondsRemaining == nil)
        for _ in 0..<2 {
            now.addTimeInterval(1)
            model.updateBytesProcessed(20_000)
        }
        #expect(model.measuredSecondsRemaining == 45)
    }

    /// A slow drive stopped for a while, then finished one tiny file. The row
    /// said "18709h 41m · 33 bytes/s". Plant: let the samples from before the
    /// stop expire, or show the speed of the last interval.
    @Test(arguments: [15.0, 40.0])
    func aTinyFileAfterAStallDoesNotSetTheSpeed(stall: Double) {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setFileCountTotal(26)
        model.setPlannedTotalBytes(737_000_000)
        for _ in 0..<10 {
            now.addTimeInterval(1)
            model.updateBytesProcessed(1_300_000)
        }
        now.addTimeInterval(stall)
        model.fileCountCompleted += 1
        model.updateBytesProcessed(500)
        #expect((model.measuredSecondsRemaining ?? .infinity) < 2 * 3600)
        #expect((model.averageBytesPerSecond ?? 0) > 100_000)
    }

    @Test func impossibleByteUpdatesAndUnrepresentableTimeDoNotReachTheDisplay() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setPlannedTotalBytes(.max)
        model.updateBytesProcessed(-1)
        #expect(model.totalBytesProcessed == 0)
        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(1)
        now = now.addingTimeInterval(2)
        model.updateBytesProcessed(1)
        #expect(model.measuredSecondsRemaining == nil)
        #expect(model.formattedTimeRemaining == TransferProgressPresentation.estimatingTimeLeft)
        model.updateBytesProcessed(.max)
        #expect(model.totalBytesProcessed == 2)
        #expect(model.formattedTimeRemaining == nil)
    }

    /// Time left is not shown from a sliver of data: "Estimating..." until two
    /// seconds of copying have been measured.
    /// Plant: in `ProgressPresentationModel.formattedTimeRemaining`, delete
    /// `observedCopySeconds >= Self.minimumObservedCopySeconds,` from the guard.
    @Test func timeLeftWaitsForMeasuredCopySpeed() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setFileCountTotal(100)
        model.setPlannedTotalBytes(1_000_000_000)
        #expect(model.formattedTimeRemaining == TransferProgressPresentation.estimatingTimeLeft)

        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(10_000_000) // first bytes: not a speed sample
        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(10_000_000) // one second measured
        #expect(model.formattedTimeRemaining == TransferProgressPresentation.estimatingTimeLeft)
        #expect(model.formattedAverageDataRate == TransferProgressPresentation.estimating)

        now = now.addingTimeInterval(1)
        model.updateBytesProcessed(10_000_000) // two seconds at 10 MB/s
        // 970 MB left at 10 MB/s is 97 s.
        #expect(model.formattedTimeRemaining == "1 min")
        #expect(model.formattedAverageDataRate?.hasSuffix("/s") == true)
    }

    /// The time before the first bytes (scanning, safety checks, opening
    /// the backups) is not copy speed, so it must not slow the estimate.
    /// Plant: in `ProgressPresentationModel.updatePerformanceMetrics`, change
    /// `if lastBytesProcessed > 0 {` to `if true {`.
    @Test func preparationTimeIsNotCopySpeed() {
        var now = Date(timeIntervalSince1970: 1_000)
        let model = ProgressPresentationModel(clock: { now })
        model.reset()
        model.setFileCountTotal(100)
        model.setPlannedTotalBytes(1_000_000_000)

        now = now.addingTimeInterval(30) // 30 s of preparation
        model.updateBytesProcessed(10_000_000)
        for _ in 0..<2 {
            now = now.addingTimeInterval(1)
            model.updateBytesProcessed(10_000_000)
        }

        // 970 MB left at the measured 10 MB/s, not at 30 MB over 32 s.
        #expect(model.formattedTimeRemaining == "1 min")
        #expect(model.averageBytesPerSecond == 10_000_000)
    }

    /// Time left counts every backup's copy: with two backups, one finished
    /// backup is half the work, so time is still left.
    /// Plant: in `SharedAppCoordinator.presentProgress`, pass `prog.totalBytes`
    /// to `setPlannedTotalBytes` (the engine's total covers one backup).
    @Test func timeLeftCountsEveryBackup() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        coordinator.destinationURLs = [folders.primary, folders.secondary]
        coordinator.sourceURL = folders.source
        // The source holds one 4-byte file.
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.sourceFolderInfo?.totalSize == 4 })

        coordinator.operationState = .inProgress
        coordinator.progress = progress(stage: .copying, overall: 0.25, files: 1, total: 2, bytes: 4, totalBytes: 4)
        #expect(await waitUntil { coordinator.progressPresentation.totalBytesProcessed == 4 })

        #expect(coordinator.progressPresentation.formattedTimeRemaining == TransferProgressPresentation.estimatingTimeLeft)
    }

    /// Before copying there is no speed yet, and the screen says so rather
    /// than showing nothing or a guess.
    /// Plant: in `TransferProgressPresentation.timeLeft`, change
    /// `case .preparing: return estimatingTimeLeft` to return `measured`.
    @Test func preparingSaysEstimating() {
        let preparing = make(state: .inProgress, progress: nil)

        #expect(preparing.phase == .preparing)
        #expect(preparing.timeRemaining == TransferProgressPresentation.estimatingTimeLeft)
    }

    /// Once copying is done, copy speed says nothing about what is left
    /// (reports, finishing), so no time is shown.
    /// Plant: in `TransferProgressPresentation.timeLeft`, move `.writingReports`
    /// into the `case .copying, .verifying: return measured` line.
    @Test func noTimeLeftWhileWritingReports() {
        let reports = make(state: .inProgress, progress: progress(stage: .generating, overall: 0.99))

        #expect(reports.phase == .writingReports)
        #expect(reports.timeRemaining == nil)
    }

    /// Resuming (`.resuming`, then `.inProgress`) keeps the run's byte and
    /// file totals, so speed and time left stay right after a resume.
    /// Plant: in `SharedAppCoordinator.setupProgressPresentation`, replace the
    /// `if presentation.isTracking { … } else if …` block with
    /// `presentation.startProgressTracking()` (a reset on resume).
    @Test func resumeKeepsByteTotals() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        coordinator.operationState = .inProgress
        coordinator.progress = progress(stage: .copying, overall: 0.25, files: 1, total: 4, bytes: 4_000)
        #expect(await waitUntil { coordinator.progressPresentation.totalBytesProcessed == 4_000 })

        coordinator.operationState = .paused(PauseInfo(
            pausedAt: Date(), currentFile: nil, filesProcessed: 1, totalFiles: 4,
            bytesProcessed: 4_000, reason: .userRequested
        ))
        coordinator.operationState = .resuming
        coordinator.operationState = .inProgress

        #expect(coordinator.progressPresentation.totalBytesProcessed == 4_000)
        #expect(coordinator.progressPresentation.fileCountTotal == 4)
        #expect(coordinator.progressPresentation.isTracking)
    }

    /// The redraw boundary: a progress tick changes `liveProgress`, which only
    /// the progress screen (and Compare) observe. The coordinator, which every
    /// shell observes, stays quiet, so the Mac window is not rebuilt per tick.
    /// Plant: in `SharedAppCoordinator.init`, add
    /// `liveProgress.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)`.
    @Test func progressTicksDoNotRedrawTheShell() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        var shellChanges = 0
        var liveChanges = 0
        let shell = coordinator.objectWillChange.sink { _ in shellChanges += 1 }
        let live = coordinator.liveProgress.objectWillChange.sink { _ in liveChanges += 1 }
        defer { shell.cancel(); live.cancel() }

        for files in 1...5 {
            coordinator.progress = progress(stage: .copying, overall: Double(files) / 10, files: files, total: 10)
        }

        #expect(liveChanges == 5)
        #expect(shellChanges == 0)
    }
}
