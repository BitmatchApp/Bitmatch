import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
struct CancellationSummaryTests {
    @Test func saysWhoStoppedItInPlainWords() {
        let expected: [TransferCancelOrigin: String] = [
            .user: "You cancelled this transfer.",
            .menu: "You cancelled this transfer.",
            .appQuit: "Stopped because BitMatch was closed.",
            .windowClose: "Stopped because BitMatch was closed.",
            .remote: "Cancelled from a paired device.",
        ]
        for (origin, text) in expected {
            #expect(SharedAppCoordinator.cancellationSummary(origin) == text)
        }
    }

    /// The saved record is what History, the queue row and the result show.
    @Test func quittingIsRecordedInPlainWords() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
        await run.value
        let record = try #require(coordinator.transferJournal.records.first)
        #expect(record.state == .cancelled)
        #expect(record.summary.hasPrefix("Stopped because BitMatch was closed."))
        #expect(!record.summary.contains("appQuit"))
        await fixture.cleanup()
    }
}
