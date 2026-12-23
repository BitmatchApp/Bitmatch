import Foundation
import Combine
import Testing
@testable import BitMatch
import BitMatchEngine

@MainActor
@Suite(.serialized)
struct LiveProblemCountTests {
    private func row(_ path: String, on backup: String = "Backup", output: String,
                     _ outcome: ResultOutcome) -> ResultRow {
        ResultRow(path: path, status: outcome.statusText, size: 8, checksum: nil,
                  destination: backup, destinationPath: output)
    }

    @Test func countsFailedFilesPerBackupAndDropsRepairedOnes() {
        let feed = LiveResultsFeed()
        feed.upsert(row("/card/A", output: "/one/A", .verified))
        #expect(feed.problemCount == 0)
        feed.upsert(row("/card/B", output: "/one/B", .checksumMismatch))
        feed.upsert(row("/card/B", output: "/one/B", .checksumMismatch))
        #expect(feed.problemCount == 1)
        // A second backup with the same name must not hide the first failure.
        feed.upsert(row("/card/B", output: "/two/B", .verified))
        #expect(feed.problemCount == 1)
        feed.upsert(row("/card/B", output: "/one/B", .verified))
        #expect(feed.problemCount == 0)
    }

    @Test func filesLeftOutOnPurposeAreNotProblems() {
        let feed = LiveResultsFeed(rows: [
            row("/card/._A", output: "/one/._A", .excludedAppleDouble),
            row("/card/.DS_Store", output: "/one/.DS_Store", .skippedFinderMetadata),
        ])
        #expect(feed.problemCount == 0)
    }

    @Test func replacingTheListRecountsOnceAnnounced() {
        let feed = LiveResultsFeed(rows: [row("/card/A", output: "/one/A", .failed)])
        #expect(feed.problemCount == 1)
        var changes = 0
        let watch = feed.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        feed.replace(with: [])
        #expect(changes == 1)
        #expect(feed.problemCount == 0)
    }

    /// The running row warns while the copy is still going, and a finished
    /// run's rows do not.
    @Test func theRunningRowShowsAFailedFile() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        #expect(TransferProgressPresentation.make(coordinator: coordinator).issueLine == nil)

        coordinator.receiveLiveResult(row("/card/A", output: "/one/A", .failed))

        #expect(TransferProgressPresentation.make(coordinator: coordinator).issueLine != nil)
        await fixture.operations.release()
        await run.value
        await fixture.cleanup()
    }
}
