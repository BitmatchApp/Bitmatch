import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
struct ByteWeightedProgressPresentationTests {
    @Test func impossibleSizesStopScansAndSuppressEstimatesWithoutHidingEmptyFiles() throws {
        #expect(try TransferByteCount.adding(1, to: .max - 1) == Int64.max)
        #expect(throws: FileOperationError.self) { try TransferByteCount.adding(1, to: .max) }
        #expect(throws: FileOperationError.self) { try TransferByteCount.adding(-1, to: 10) }
        #expect(TransferByteCount.total([0, 0]) == 0)
        #expect(TransferByteCount.total([.max, 1]) == nil)
        #expect(TransferByteCount.planned(sourceBytes: 0, destinations: 2) == 0)
        #expect(TransferByteCount.planned(sourceBytes: .max, destinations: 1) == .max)
        #expect(TransferByteCount.planned(sourceBytes: .max, destinations: 2) == nil)
        #expect(TransferByteCount.planned(sourceBytes: -1, destinations: 1) == nil)
        #expect(TransferByteCount.planned(sourceBytes: 12, destinations: 2) == 24)
    }

    @Test func invalidFractionsKeepCopyAndCompareIndeterminate() {
        for value in [Double.nan, .infinity, -.infinity] {
            let progress = OperationProgress(overallProgress: value, currentFile: nil, filesProcessed: 1,
                totalFiles: 2, currentStage: .copying, speed: nil, elapsedTime: nil, averageSpeed: nil,
                peakSpeed: nil, bytesProcessed: nil, totalBytes: nil)
            let live = TransferProgressPresentation.make(state: .copying, isRunning: true,
                progress: progress, sourceName: nil, destinations: [], speed: nil,
                timeRemaining: nil, elapsed: nil, issueCount: 0, device: .mac(isLaptop: false))
            #expect(live.fraction == nil)
            #expect(live.percentText == nil)
            #expect(CardSafetyState.make(state: .copying, verdict: .issues, progress: value) == .copying(progress: nil))
            let compare = CompareProgressPresentation(fraction: value, filesProcessed: 1, totalFiles: 2, currentFile: nil)
            #expect(compare.displayFraction == nil)
            #expect(!compare.percentText.contains("%"))
        }
    }

    @Test func handoffUsesSelectedByteWorkAndNeverResetsOrFinishesEarly() {
        let pipeline = OperationProgress(overallProgress: 1, currentFile: nil,
            filesProcessed: 2, totalFiles: 2, currentStage: .completed,
            speed: nil, elapsedTime: nil, averageSpeed: nil, peakSpeed: nil,
            bytesProcessed: 200, totalBytes: 100, workBytesProcessed: 500, totalWorkBytes: 500)
        let withMHL = CopyVerifyExecutor.pipelineProgress(pipeline, destinationCount: 2, includeMHL: true)
        #expect(abs(withMHL.overallProgress - 5.0 / 7.0) < 0.00001)
        let beginning = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 0, totalBytes: 200,
            filesProcessed: 0, totalFiles: 2, published: false), precedingWorkBytes: 500)
        let midway = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 100, totalBytes: 200,
            filesProcessed: 1, totalFiles: 2, published: false), precedingWorkBytes: 500)
        let published = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 200, totalBytes: 200,
            filesProcessed: 2, totalFiles: 2, published: true), precedingWorkBytes: 500)
        #expect(beginning.overallProgress == withMHL.overallProgress)
        #expect(midway.overallProgress > beginning.overallProgress)
        #expect(published.overallProgress == 0.99)
        #expect(published.currentStage == .generating)
        #expect(CopyVerifyExecutor.pipelineProgress(pipeline, destinationCount: 2, includeMHL: false).overallProgress == 0.99)
        // Mapping the bar cannot change actual copied bytes.
        #expect(withMHL.bytesProcessed == pipeline.bytesProcessed)
    }

    @Test func failedBackupKeepsItsUnfinishedBudgetDuringPartialHandoff() {
        // Two backups reserved 500 pipeline units + 200 handoff units.
        // One failed early: only 300 pipeline units and one 100-byte job remain.
        let partial = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 0, totalBytes: 100,
            filesProcessed: 0, totalFiles: 1, published: false), precedingWorkBytes: 500,
            precedingCompletedWorkBytes: 300, reservedHandoffBytes: 200)
        let onePublished = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 100, totalBytes: 100,
            filesProcessed: 1, totalFiles: 1, published: true), precedingWorkBytes: 500,
            precedingCompletedWorkBytes: 300, reservedHandoffBytes: 200)
        let noJobs = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 0, totalBytes: 0,
            filesProcessed: 0, totalFiles: 0, published: false), precedingWorkBytes: 500,
            precedingCompletedWorkBytes: 300, reservedHandoffBytes: 200)
        #expect(partial.overallProgress == 3.0 / 7.0)
        #expect(onePublished.overallProgress == 4.0 / 7.0)
        #expect(noJobs.overallProgress == partial.overallProgress)
    }

    @Test func tinyFinishedCardCannotSpendAHugeWaitingCardsProgress() {
        let tiny = row(state: .safeToErase, work: 1)
        let huge = row(state: .copying(progress: 0), fraction: 0, work: 999)
        let started = QueueAccessoryPresentation.weightedProgress(rows: [tiny, huge])
        #expect(started == 0.001)
        var half = huge
        half = row(state: .verifying(progress: 50), fraction: 0.5, work: 999)
        #expect(QueueAccessoryPresentation.weightedProgress(rows: [tiny, half]) == 0.5005)
        #expect(QueueAccessoryPresentation.weightedProgress(rows: [tiny, row(state: .waiting, work: nil)]) == nil)
        #expect(QueueAccessoryPresentation.weightedProgress(rows: [row(state: .finishing(progress: 100), fraction: 1, work: 100)]) == 0.99)
    }

    @Test func destinationBarsPreferByteWorkOverEqualFileCounts() throws {
        let update = OperationProgress(overallProgress: 0.4, currentFile: nil,
            filesProcessed: 2, totalFiles: 4, currentStage: .copying, speed: nil,
            elapsedTime: nil, averageSpeed: nil, peakSpeed: nil, bytesProcessed: 2, totalBytes: 1000,
            perDestinationTotals: [2, 2], perDestinationCompleted: [1, 1], perDestinationProgress: [0.001, 0.7])
        let rows = TransferProgressPresentation.rows(destinations: [URL(fileURLWithPath: "/one"), URL(fileURLWithPath: "/two")],
            progress: update, phase: .copying)
        #expect(rows[0].fraction == 0.001)
        #expect(rows[1].fraction == 0.7)
        #expect(rows[0].countText == "1 of 2")
    }

    private func row(state: CardSafetyState, fraction: Double? = nil, work: Double?) -> QueueSessionRow {
        QueueSessionRow(id: UUID(), cardName: "Card", evidence: nil, destinations: "Backup",
            safetyState: state, progressFraction: fraction, action: nil, cause: nil, copySummary: "",
            outcome: nil, destinationNames: ["Backup"], verificationModeName: "Standard", estimatedWorkBytes: work)
    }
}
