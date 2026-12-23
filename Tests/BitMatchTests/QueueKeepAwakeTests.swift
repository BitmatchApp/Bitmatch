import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// The Mac must not fall asleep between two queued cards or while results are
/// being saved, and must be free to sleep once nothing is left to do.
@MainActor
@Suite(.serialized)
struct QueueKeepAwakeTests {
    /// Counts holds instead of taking a real one.
    private final class CountingPreventer: TransferSleepPreventing {
        private(set) var begun = 0
        private(set) var ended = 0
        var active: Int { begun - ended }
        func beginActivity(reason: String) -> NSObjectProtocol? { begun += 1; return NSObject() }
        func endActivity(_ activity: NSObjectProtocol) { ended += 1 }
    }

    private func makeCoordinator(
        _ folders: CoordinatorFolders, _ preventer: CountingPreventer, settling: (() -> Void)? = nil
    ) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            sleepPreventer: preventer,
            beforeFinalReportSettlement: { settling?() }
        )
    }

    private func enqueueCard(_ name: String, _ folders: CoordinatorFolders, _ coordinator: SharedAppCoordinator) throws -> URL {
        let card = folders.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: card.appendingPathComponent("\(name).MP4"))
        try coordinator.enqueue(source: card, destinations: [folders.primary],
                                verificationMode: .standard, generateASCMHL: false)
        return card
    }

    @Test func oneHoldCoversTheWholeQueue() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let preventer = CountingPreventer()
        var activeWhileSettling: [Int] = []
        let coordinator = makeCoordinator(folders, preventer) { activeWhileSettling.append(preventer.active) }
        _ = try enqueueCard("one", folders, coordinator)
        _ = try enqueueCard("two", folders, coordinator)
        #expect(preventer.begun == 0)

        coordinator.startQueue()
        #expect(preventer.active == 1)
        try #require(await waitUntil(timeout: .seconds(30)) { coordinator.queueSessionEnded && preventer.active == 0 })

        #expect(coordinator.transferJournal.records.filter { $0.state == .completed }.count == 2)
        #expect(activeWhileSettling == [1, 1])
        #expect(preventer.begun == 1)
        #expect(preventer.ended == 1)
    }

    @Test func aQueueStoppedByAProblemLetsTheMacSleep() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let preventer = CountingPreventer()
        let coordinator = makeCoordinator(folders, preventer)
        let card = try enqueueCard("missing", folders, coordinator)
        _ = try enqueueCard("waiting", folders, coordinator)
        try FileManager.default.removeItem(at: card)

        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) { !coordinator.queueIsRunning && preventer.active == 0 })

        #expect(coordinator.transferJournal.records.contains { $0.state == .queued })
        #expect(preventer.begun == 1)
        #expect(preventer.ended == 1)
    }

    @Test func cancellingADirectTransferReleasesTheHold() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let preventer = CountingPreventer()
        let operations = RecordingFileOperations(blocked: true)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(), sleepPreventer: preventer
        )
        coordinator.destinationURLs = [folders.primary]
        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(30)) { coordinator.transferReadiness.isReady })
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(10)) { await operations.starts.count == 1 })
        #expect(preventer.active == 1)
        coordinator.cancelOperation()
        await operations.release()
        await run.value
        #expect(preventer.active == 0)
        #expect(preventer.begun == 1)
    }
}
