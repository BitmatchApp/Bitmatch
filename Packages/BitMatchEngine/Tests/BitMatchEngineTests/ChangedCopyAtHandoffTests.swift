import Foundation
import Testing
@testable import BitMatchEngine

/// The ASC MHL step reads the copies again. What it finds changed must fail
/// that file, and the backup may no longer say its files are verified.
struct ChangedCopyAtHandoffTests {
    /// Plant: drop the `changedFile` case from `writeASCMHL`.
    @Test func aChangedCopyFailsItsRowAndWithdrawsTheStatusFile() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try DisposableTransferFixture(seed: 11, fileCount: 2, bytesPerFile: 64)
            defer { fixture.cleanup() }
            // Both backups publish directly, so each has a status file.
            var operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                fanOutHooks: DestinationWriter.FanOutHooks(forceDirectFinalPublication: { _ in true }))
                .performFileOperation(
                    sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                    settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
            let plan = TransferCompletion.ascmhlPlan(
                results: operation.results, sourceFiles: operation.sourceManifest, destinations: fixture.destinations,
                source: fixture.source, settings: operation.settings,
                skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            try #require(plan.jobs.count == 2, "\(plan.issues)")
            #expect(try statuses(in: plan.jobs[0].root) == [.filesVerified])

            let victim = try #require(plan.jobs[0].files.first { $0.size > 0 })
            let copy = plan.jobs[0].root.appendingPathComponent(victim.relativePath)
            try Data(repeating: 0xEE, count: Int(victim.size)).write(to: copy)

            var changed: [URL] = []
            let issues = try TransferCompletion.writeASCMHL(
                plan.jobs, planIssues: plan.issues, startTime: operation.startTime, source: fixture.source,
                toolVersion: "test", changedCopy: { changed.append($0) })
            #expect(!issues.isEmpty)
            #expect(changed.count == 1)

            let failed = operation.failChangedCopies(changed)
            #expect(failed.count == 1)
            let row = try #require(failed.first.map { operation.results[$0] })
            #expect(!row.success)
            #expect(row.failureReason == ResultFailureReason.destinationChangedAfterCheck.rawValue)
            #expect(row.recordedChecksumBeforeFailure != nil)
            #expect(ResultPathMatch.comparablePath(row.destinationURL.path) == ResultPathMatch.comparablePath(copy.path))
            #expect(operation.results.filter { !$0.success }.count == 1)
            #expect(operation.liveEvidence == nil)
            #expect(try statuses(in: plan.jobs[0].root) == [.incomplete])
            #expect(try statuses(in: plan.jobs[1].root) == [.filesVerified])
        }
    }

    private func statuses(in root: URL) throws -> [TransferStatusMarker.Status] {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { TransferStatusMarker.hasExactName($0) }
            .compactMap { TransferStatusMarker.validatedStatus(at: root.appendingPathComponent($0), relativePath: $0) }
    }
}
