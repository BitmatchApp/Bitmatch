import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// Backup choices that wait behind a drive that does not answer, or behind a
/// queued card opened for editing. Every drive here is a temporary folder.
@MainActor
struct SetupStuckDriveTests {
    @MainActor
    private final class Log {
        var refusals: [String] = []
        var finished = 0
    }

    /// Clicks each folder in turn, as Setup does. Reading `stuck` waits for
    /// `gate`.
    private func choose(
        _ folders: [URL], on coordinator: SharedAppCoordinator, stuck: URL, gate: DriveWorkerGate,
        limit: Duration, queue: BackupSelectionQueue, log: Log
    ) {
        let worker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
        let selection = SetupLocationSelection(
            coordinator: coordinator, addBackup: { _ in nil }, removeBackup: { _ in }
        )
        let editingID = coordinator.editingSetupTransferID
        for folder in folders {
            queue.add([folder]) { urls in
                let refused = try? await selection.addBackupsInTurn(
                    urls, editingID: editingID, queue: queue, worker: worker, jobKey: "test.backup",
                    limit: limit, readDrive: { if $0 == stuck { gate.wait() } }
                )
                log.refusals += refused ?? ["cancelled"]
                log.finished += 1
            }
        }
    }

    private func makeCoordinator(_ folders: CoordinatorFolders) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            driveAccessWorker: DriveAccessWorker(useBlockingThreads: true)
        )
    }

    /// The first drive never answers. A card is chosen, so this also proves
    /// that the stuck read does not hold the card's mount.
    /// Plant: in `drivesAnswer`, drop `worker.cancel(jobKey:)`, or reserve
    /// the card's mount as well.
    @Test func aDriveThatNeverAnswersDoesNotBlockTheNextOne() async throws {
        let folders = try CoordinatorFolders()
        let gate = DriveWorkerGate()
        defer { gate.release(); folders.cleanup() }
        let coordinator = makeCoordinator(folders)
        coordinator.sourceURL = folders.source
        let (queue, log) = (BackupSelectionQueue(), Log())
        defer { queue.cancelAll() }

        choose([folders.primary, folders.secondary], on: coordinator, stuck: folders.primary,
               gate: gate, limit: .milliseconds(100), queue: queue, log: log)

        #expect(await waitUntil(timeout: .seconds(10)) { log.finished == 2 })
        #expect(coordinator.destinationURLs == [folders.secondary])
        #expect(log.refusals == [SetupLocationSelection.noAnswerReason([folders.primary])])
    }

    /// Plant: in `drivesAnswer`, ignore `queue.hasWaiting`.
    @Test func aSlowDriveAloneIsNotGivenUp() async throws {
        let folders = try CoordinatorFolders()
        let gate = DriveWorkerGate()
        defer { gate.release(); folders.cleanup() }
        let coordinator = makeCoordinator(folders)
        let (queue, log) = (BackupSelectionQueue(), Log())
        defer { queue.cancelAll() }

        choose([folders.primary], on: coordinator, stuck: folders.primary,
               gate: gate, limit: .milliseconds(50), queue: queue, log: log)
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })
        try await Task.sleep(for: .milliseconds(500))
        #expect(log.finished == 0)
        gate.release()

        #expect(await waitUntil(timeout: .seconds(10)) { log.finished == 1 })
        #expect(coordinator.destinationURLs == [folders.primary])
        #expect(log.refusals.isEmpty)
    }

    /// Plant: in `rechecking`, compare with the edit open when the check
    /// starts instead of `editingID`.
    @Test func choicesMadeBeforeAnEditStayOutOfIt() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        let gate = DriveWorkerGate()
        defer { gate.release(); fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        let extra = ["third", "fourth"].map {
            fixture.folders.root.appendingPathComponent($0, isDirectory: true)
        }
        for folder in extra {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let (queue, log) = (BackupSelectionQueue(), Log())
        defer { queue.cancelAll() }

        choose(extra, on: coordinator, stuck: extra[0], gate: gate,
               limit: .seconds(60), queue: queue, log: log)
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })
        try await coordinator.editSetupTransferPrepared(id: id)
        let edited = coordinator.destinationURLs
        gate.release()

        #expect(await waitUntil(timeout: .seconds(10)) { log.finished == 2 })
        #expect(coordinator.editingSetupTransferID == id)
        #expect(coordinator.destinationURLs == edited)
        let changed = SetupLocationSelection.selectionChangedReason
        #expect(log.refusals == [changed, changed])
    }

    @Test func theMessageNamesTheDriveFromItsPath() {
        let folder = URL(fileURLWithPath: "/Volumes/RAID_A/Backups/Today", isDirectory: true)
        #expect(SetupLocationSelection.noAnswerReason([folder])
            == "BitMatch could not check “RAID_A”. The drive may be busy or not responding. Choose it again when it is ready.")
    }
}
