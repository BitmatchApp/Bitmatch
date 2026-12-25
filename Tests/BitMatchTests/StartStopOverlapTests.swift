import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// A start, a stop, a check and the queue that meet at the same moment.
@MainActor
@Suite(.serialized)
struct StartStopOverlapTests {
    /// Holds one folder's drive until the test lets it go.
    private func hold(_ url: URL, on worker: DriveAccessWorker, with gate: DriveWorkerGate) async throws -> Task<Void, Error> {
        let held = Task {
            try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: url), jobKey: "test.hold") { gate.wait() }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })
        return held
    }

    /// Plant: in `isModeSwitchLocked`, drop `pendingStart != nil`.
    @Test func theTabsStayWhileAProjectCardStarts() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let held = try await hold(fixture.folders.primary, on: coordinator.selectionWorker, with: gate)

        let start = Task { await coordinator.startProjectOperation() }
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.isPreparingTransferStart })
        coordinator.switchMode(to: .compareFolders)
        #expect(coordinator.currentMode == .copyAndVerify)

        gate.release()
        try await held.value
        _ = await start.value
        #expect(await fixture.waitUntilIdle())
        #expect(!coordinator.isModeSwitchLocked)
    }

    /// Plant: in `executeOperation`, do not set `currentMode`.
    @Test func aRunningCopyIsNeverShownAsACheck() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.currentMode = .compareFolders

        let run = Task { await coordinator.startOperation() }
        #expect(await waitUntil(timeout: .seconds(20)) { await fixture.operations.starts.count == 1 })
        #expect(coordinator.currentMode == .copyAndVerify)
        #expect(TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: coordinator.isOperationInProgress, queueIsRunning: coordinator.queueIsRunning,
            isCopyAndVerifyMode: coordinator.currentMode == .copyAndVerify,
            lastOperationWasCompare: coordinator.lastOperationWasCompare))

        await fixture.operations.release()
        await run.value
    }
}
