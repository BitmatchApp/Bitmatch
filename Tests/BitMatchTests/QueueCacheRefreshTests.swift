import Combine
import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// The queue and History reuse finished rows without repeating work, and
/// never keep an older, safer verdict.
@MainActor
struct QueueCacheRefreshTests {
    /// Plant: put `invalidateReportHandling` back above the pending check.
    @Test func scrollingPastARowWithNothingPendingPublishesNothing() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let record = try fixture.record(state: .completed)
        let journal = try fixture.journal([record])
        var publications = 0
        let subscription = journal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<20 { journal.retryPendingReportWithdrawalsFromView(id: record.id) }
        journal.retryPendingReportWithdrawals(id: record.id)
        #expect(publications == 0)
    }

    /// Plant: remove the cached branch from `collapsesIntoLaterAttempt`.
    @Test func progressTicksDoNotRescanEarlierAttempts() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let first = try fixture.record(state: .failed)
        let retry = try fixture.record(state: .completed, retryOf: first.id)
        let journal = try fixture.journal([retry, first])
        for _ in 0..<30 {
            let rows = fixture.rows(journal, ids: [first.id, retry.id])
            #expect(rows.map(\.id) == [retry.id])
            #expect(rows.first?.earlierAttemptIDs == [first.id])
        }
        #expect(journal.completedQueueRowBuildCount == 2)
    }

    @Test func anEarlierAttemptUsesTheRowAlreadyBuiltForIt() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let first = try fixture.record(state: .completed)
        let second = try fixture.record(state: .completed)
        var issue = first
        issue.state = .issues
        let built = try #require(QueueSessionPresentation.completedRow(for: issue, in: [issue]))
        #expect(built.safetyState == .needsAttention)
        var derivations = 0
        let queue = QueueSessionPresentation.make(
            records: [second, first], sessionIDs: [first.id, second.id], progress: nil, mountedSourceIDs: [],
            completedRows: [first.id: built], onCompletedRowBuilt: { derivations += 1 }
        )
        #expect(queue.rows.map(\.id) == [second.id])
        #expect(derivations == 1, "Only the row without a cached copy is derived")
    }

    /// Plant: stop emptying `completedQueueRows` when `records` changes.
    @Test func aFaultFoundInAnEarlierAttemptWithdrawsACachedSafeRow() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let first = try fixture.record(state: .queued)
        let retry = try fixture.record(state: .completed, retryOf: first.id)
        let journal = try fixture.journal([retry, first])
        let before = try #require(fixture.rows(journal, ids: [retry.id]).first)
        #expect(before.safetyState == .safeToErase)
        #expect(fixture.rows(journal, ids: [retry.id]).first == before)

        // Only the other record changes. The cached row must not survive it.
        try journal.fail(id: first.id, summary: "The card could not be read", reason: .sourceReadFailed)
        let after = try #require(fixture.rows(journal, ids: [retry.id]).first)
        #expect(after.safetyState == .needsAttention)
        #expect(!after.showsSafeHero)
        #expect(after.action == .review)
    }
}

@MainActor
private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bitmatch-queue-refresh-\(UUID().uuidString)")
    let card: URL
    let backup: URL
    let now = Date(timeIntervalSince1970: 1_000)

    init() throws {
        card = root.appendingPathComponent("Card", isDirectory: true)
        backup = root.appendingPathComponent("Backup", isDirectory: true)
        for folder in [card, backup] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    /// Every record is the same card, so two of them are two attempts.
    func record(state: LocalTransferState, retryOf: UUID? = nil) throws -> LocalTransferRecord {
        var record = LocalTransferRecord(
            id: UUID(), createdAt: now, source: try LocalTransferResource(url: card),
            destinations: [try LocalTransferResource(url: backup)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
            independentDestinationCount: 1, retryOf: retryOf
        )
        record.state = state
        guard state != .queued else { return record }
        let outcome: ResultOutcome = state == .completed ? .verified : .failed
        record.summary = state == .completed ? "Verified" : "The backup ran out of space"
        record.plannedFileCounts = [1]
        record.results = [ResultRow(
            path: card.appendingPathComponent("clip.mov").path, status: outcome.statusText, size: 64,
            checksum: outcome == .verified ? "abc" : nil, destination: "Backup",
            destinationPath: backup.appendingPathComponent("clip.mov").path,
            failureReason: outcome == .verified ? nil : ResultFailureReason.outOfSpace.rawValue
        )]
        record.startedAt = now.addingTimeInterval(-15)
        record.endedAt = now
        return record
    }

    /// Newest first, as the journal stores them.
    func journal(_ records: [LocalTransferRecord]) throws -> LocalTransferJournal {
        let url = root.appendingPathComponent("history.json")
        try JSONEncoder().encode(records).write(to: url)
        let journal = LocalTransferJournal(fileURL: url)
        #expect(journal.persistenceError == nil)
        return journal
    }

    func rows(_ journal: LocalTransferJournal, ids: Set<UUID>) -> [QueueSessionRow] {
        journal.queuePresentation(sessionIDs: ids, progress: nil, mountedSourceIDs: ids, now: now).rows
    }
}
