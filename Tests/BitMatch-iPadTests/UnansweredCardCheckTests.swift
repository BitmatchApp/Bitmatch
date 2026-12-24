import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch_iPad

/// iPhone and iPad can't tell why a card or a backup could not be read, so
/// such a check has no answer.
@MainActor
struct UnansweredCardCheckTests {
    /// The row asks to keep the card, and nothing is recorded as changed. The
    /// notice and the sound may not call the card safe either.
    /// Plant: in `recheck`, only retire the check on iOS.
    @Test func aCheckThatCannotReadTheFilesWithdrawsTheClaim() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-unanswered-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card", isDirectory: true)
        let backup = root.appendingPathComponent("backup", isDirectory: true)
        for folder in [card, backup] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let clip = card.appendingPathComponent("A.MP4")
        try Data("clip".utf8).write(to: clip)
        let journal = LocalTransferJournal(fileURL: root.appendingPathComponent("history.json"))
        journal.isUnmounted = { _, _ in false }
        let id = try journal.enqueue(
            sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let row = ResultRow(
            path: clip.path, status: ResultOutcome.verified.statusText, size: 4, checksum: "abc",
            destination: "backup", destinationPath: backup.appendingPathComponent("A.MP4").path)
        try journal.finish(
            id: id, results: [row], summary: "Verified", hadIssues: false,
            liveCheck: LiveCardCheck { _, _ in throw CocoaError(.fileReadNoPermission) })
        try #require(journal.canRecheck(id))
        var withdrawn: [UUID] = []
        journal.onClaimWithdrawn = { withdrawn.append($0) }

        let unchanged = await journal.recheck(id, using: DriveAccessWorker(useBlockingThreads: true))
        #expect(!unchanged)
        #expect(!journal.canRecheck(id))
        #expect(!journal.changedIDs.contains(id))
        #expect(journal.claimWasWithdrawn(id))
        // Its notice goes too.
        // Plant: don't call `onClaimWithdrawn` in `withdrawWithoutAnswer`.
        #expect(withdrawn == [id])
    }
}
