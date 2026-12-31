import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// Setup's own card and backup choices when a second one arrives while the
/// first is still being checked. Every drive here is a temporary folder.
@MainActor
struct SetupChoiceQueueTests {
    @MainActor
    private final class Log {
        var refusals: [String] = []
        var calls = 0
        var finished = false
    }

    private struct Held {
        let folders: CoordinatorFolders
        let worker: DriveAccessWorker
        let coordinator: SharedAppCoordinator
        let gate: DriveWorkerGate
        let blocker: Task<Void, any Error>
        let selection: SetupLocationSelection

        @MainActor func release() async throws {
            gate.release()
            try await blocker.value
        }
    }

    /// A coordinator whose checks of `folder` wait until `release()`.
    private func hold(_ folder: KeyPath<CoordinatorFolders, URL>) async throws -> Held {
        let folders = try CoordinatorFolders()
        let worker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            driveAccessWorker: worker
        )
        let gate = DriveWorkerGate()
        let mount = DriveAccessWorker.mountKey(for: folders[keyPath: folder])
        let blocker = Task<Void, any Error> {
            try await worker.perform(mountKey: mount, jobKey: "test.hold") { gate.wait() }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })
        let selection = SetupLocationSelection(
            coordinator: coordinator, addBackup: { _ in nil }, removeBackup: { _ in }
        )
        return Held(folders: folders, worker: worker, coordinator: coordinator,
                    gate: gate, blocker: blocker, selection: selection)
    }

    /// Plant: in `BackupSelectionQueue.run`, call `cancelAll()` first (the
    /// old rule: a second click cancelled the first).
    @Test func twoQuickBackupsAreBothKeptInOrder() async throws {
        let held = try await hold(\.primary)
        defer { held.gate.release(); held.folders.cleanup() }
        let queue = BackupSelectionQueue()
        let (selection, worker) = (held.selection, held.worker)
        let log = Log()
        for folder in [held.folders.primary, held.folders.secondary] {
            queue.add([folder]) { urls in
                let refused = try? await selection.addBackupsRechecking(
                    urls, editingID: nil, worker: worker, jobKey: "test.backup")
                log.refusals += refused ?? ["cancelled"]
            }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount > 0 })
        #expect(held.coordinator.destinationURLs.isEmpty)

        try await held.release()

        #expect(await waitUntil(timeout: .seconds(10)) { held.coordinator.destinationURLs.count == 2 })
        #expect(held.coordinator.destinationURLs == [held.folders.primary, held.folders.secondary])
        #expect(log.refusals.isEmpty)
    }

    /// Plant: in `BackupSelectionQueue.add`, drop the `pendingPaths` filter.
    @Test func aSecondClickOnTheSameDriveIsNotASecondChoice() async {
        let queue = BackupSelectionQueue()
        let drive = URL(fileURLWithPath: "/Volumes/RAID_A", isDirectory: true)
        let log = Log()
        queue.add([drive]) { _ in log.calls += 1 }
        queue.add([drive]) { _ in log.calls += 1 }
        queue.run { log.finished = true }
        #expect(await waitUntil { log.finished })
        #expect(log.calls == 1)

        // Once checked, it can be chosen again.
        queue.add([drive]) { _ in log.calls += 1 }
        #expect(await waitUntil { log.calls == 2 })
    }

    /// Plant: in `rechecking`, loop `0..<1`.
    @Test func aBackupSurvivesTheCardChangingDuringItsCheck() async throws {
        let held = try await hold(\.primary)
        defer { held.gate.release(); held.folders.cleanup() }
        let (selection, worker, primary) = (held.selection, held.worker, held.folders.primary)
        let choice = Task { try await selection.addBackupsRechecking([primary], editingID: nil, worker: worker, jobKey: "test.backup") }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount > 0 })

        held.coordinator.sourceURL = held.folders.source
        try await held.release()

        #expect(try await choice.value == [])
        #expect(held.coordinator.destinationURLs == [primary])
        #expect(held.coordinator.sourceURL == held.folders.source)
    }

    /// The second attempt is the whole check, against the new card.
    @Test func theRecheckStillRefusesABackupThatIsNowTheCard() async throws {
        let held = try await hold(\.primary)
        defer { held.gate.release(); held.folders.cleanup() }
        let (selection, worker, primary) = (held.selection, held.worker, held.folders.primary)
        let choice = Task { try await selection.addBackupsRechecking([primary], editingID: nil, worker: worker, jobKey: "test.backup") }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount > 0 })

        held.coordinator.sourceURL = primary
        try await held.release()

        #expect(try await choice.value.count == 1)
        #expect(held.coordinator.destinationURLs.isEmpty)
    }

    @Test func aCardSurvivesTheBackupsChangingDuringItsCheck() async throws {
        let held = try await hold(\.source)
        defer { held.gate.release(); held.folders.cleanup() }
        let (selection, worker, card) = (held.selection, held.worker, held.folders.source)
        let choice = Task { try await selection.chooseSourceRechecking(card, worker: worker, jobKey: "test.source") }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount > 0 })

        held.coordinator.destinationURLs = [held.folders.primary]
        try await held.release()

        #expect(try await choice.value == [])
        #expect(held.coordinator.sourceURL == card)
        #expect(held.coordinator.destinationURLs == [held.folders.primary])
    }

    /// Plant: in `chooseSourceRechecking`, pass `stillWanted: { true }`.
    @Test func aNewerCardIsNotReplacedByAnOlderCheck() async throws {
        let held = try await hold(\.source)
        defer { held.gate.release(); held.folders.cleanup() }
        let (selection, worker, card) = (held.selection, held.worker, held.folders.source)
        let choice = Task { try await selection.chooseSourceRechecking(card, worker: worker, jobKey: "test.source") }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount > 0 })

        held.coordinator.sourceURL = held.folders.secondary
        try await held.release()

        await #expect(throws: CancellationError.self) { try await choice.value }
        #expect(held.coordinator.sourceURL == held.folders.secondary)
    }

    /// Plant: skip either half of `check` in a prepared choice.
    @Test func aRemoteChoiceThatNoLongerHoldsChangesNothing() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let app = fixture.coordinator
        let (source, backups) = (app.sourceURL, app.destinationURLs)
        let other = fixture.folders.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        struct Gone: Error {}
        let checks = [RemoteChoiceCheck(onDisk: { throw Gone() }, beforeApplying: {}),
                      RemoteChoiceCheck(onDisk: {}, beforeApplying: { throw Gone() })]
        for check in checks {
            await #expect(throws: Gone.self) {
                try await app.chooseSourcePrepared(other, worker: app.selectionWorker, jobKey: "test.source", check: check)
            }
            await #expect(throws: Gone.self) {
                try await app.addBackupsPrepared([other], worker: app.selectionWorker, jobKey: "test.backup", check: check)
            }
        }
        #expect(app.sourceURL == source)
        #expect(app.destinationURLs == backups)
    }

    /// Plant: restore the word "staged".
    @Test func aCardAlreadyWaitingIsNamedInPlainWords() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()

        let refusals = try await coordinator.chooseSourcePrepared(
            fixture.folders.source, worker: coordinator.selectionWorker, jobKey: "test.source"
        )

        #expect(refusals == ["This card is already in the queue."])
    }
}
