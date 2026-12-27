import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// A card pulled mid-copy and put back can be retried from its row.
@MainActor
struct CardReturnedRetryTests {
    private let pulled = ResultFailureReason.sourceNotConnected.rawValue

    private func row(_ record: LocalTransferRecord, returned: Bool, paused: Bool = false,
                     history: [LocalTransferRecord]? = nil) throws -> (QueueSessionRow, QueueSessionPresentation) {
        let queue = QueueSessionPresentation.make(
            records: history ?? [record], sessionIDs: [record.id], progress: nil, mountedSourceIDs: [],
            pausedRecordID: paused ? record.id : nil, returnedCardIDs: returned ? [record.id] : [])
        return (try #require(queue.rows.first { $0.id == record.id }), queue)
    }

    @Test func returnedCardOffersRetryAndStaysUnsafe() throws {
        let fixture = try QueuePresentationFixture(); defer { fixture.cleanup() }
        let record = try fixture.record(name: "A001", state: .interrupted,
            results: [.verified, .failed], summary: "The card was disconnected.", failureReason: pulled)
        #expect(QueueSessionPresentation.canRetryWhenCardReturns(record, in: [record]))

        let (away, awayQueue) = try row(record, returned: false, paused: true)
        #expect(!away.offersRetry)
        #expect(away.metaLine().contains("disconnected"))
        #expect(awayQueue.pausedStripText == "Paused at A001. Keep that card until you review it.")

        let (back, queue) = try row(record, returned: true, paused: true)
        #expect(back.offersRetry)
        #expect(back.metaLine().hasPrefix("Unfinished · The card is back. Retry to finish the copy"))
        #expect(back.queueLabel == "Keep the card")
        #expect(back.action == .review)
        #expect(queue.pausedStripText == "A001 is back. Retry to finish the copy.")
        #expect(queue.tally.safeToErase == 0)
    }

    @Test func anyOtherProblemStillNeedsReview() throws {
        let fixture = try QueuePresentationFixture(); defer { fixture.cleanup() }
        var mixed = try fixture.record(name: "A002", state: .interrupted, results: [.failed], failureReason: pulled)
        mixed.results += try fixture.record(name: "A002", state: .interrupted, results: [.failed],
            failureReason: ResultFailureReason.sourceReadFailed.rawValue).results
        let cancelled = try fixture.record(name: "A003", state: .interrupted, results: [.verified])
        let unnamed = try fixture.record(name: "A004", state: .issues, results: [.verified, .failed])
        for record in [mixed, cancelled, unnamed] {
            #expect(!QueueSessionPresentation.canRetryWhenCardReturns(record, in: [record]), "\(record.source.url.lastPathComponent)")
            #expect(try !row(record, returned: true).0.offersRetry)
        }
    }

    @Test func queuedRetryIsNotOfferedTwice() throws {
        let fixture = try QueuePresentationFixture(); defer { fixture.cleanup() }
        let record = try fixture.record(name: "A005", state: .interrupted, results: [.failed], failureReason: pulled)
        let again = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: record.source, destinations: record.destinations,
            verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
            retryOf: record.id)
        #expect(again.state == .queued)
        #expect(!QueueSessionPresentation.canRetryWhenCardReturns(record, in: [again, record]))
    }

    /// Plant: clear the known cards at the start of a recheck.
    @Test func recheckKeepsTheButtonStillAndDropsACardThatLeft() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("card-returned-\(UUID().uuidString)", isDirectory: true)
        let card = root.appendingPathComponent("CARD"), away = root.appendingPathComponent("AWAY")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let resources = [id: try LocalTransferResource(url: card)]
        let model = SourceAvailabilityModel(worker: DriveAccessWorker(maxConcurrent: 1, maxQueued: 2)) { _ in true }
        func settles(_ wanted: Set<UUID>) async -> Bool {
            for _ in 0..<800 where model.availableIDs != wanted { try? await Task.sleep(for: .milliseconds(5)) }
            return model.availableIDs == wanted
        }
        model.recheck(resources: resources)
        #expect(await settles([id]))
        model.recheck(resources: resources)
        #expect(model.availableIDs == [id])
        // Another folder at the same path is not this card.
        try FileManager.default.moveItem(at: card, to: away)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        model.recheck(resources: resources)
        try FileManager.default.removeItem(at: away)
        #expect(await settles([]))
    }
}
