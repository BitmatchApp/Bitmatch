import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// The real copy, held until the test lets it go on.
/// Real copies that wait until the test releases them.
final class HeldPipeline: FileOperationsService, @unchecked Sendable {
    let gate = RecordingOperationsGate(blocked: true)
    private let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)

    func performFileOperation(
        sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode, settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?, progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        await gate.record(RecordedStart(
            source: sourceURL, destinations: destinationURLs, label: settings.label,
            destinationPathComponents: settings.destinationPathComponents, mode: verificationMode,
            skipFinderViewFiles: settings.skipFinderViewFiles))
        return try await pipeline.performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs, verificationMode: verificationMode,
            settings: settings, estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, onFileResult: onFileResult)
    }

    func cancelOperation() { pipeline.cancelOperation(); let gate = gate; Task { await gate.release() } }
    func pauseOperation() async { await pipeline.pauseOperation() }
    func resumeOperation() async { await pipeline.resumeOperation() }
}

/// A card added while another one copies uses the running transfer's choices,
/// but never what BitMatch found out about the other card.
@MainActor
@Suite(.serialized)
struct AddedCardSettingsTests {
    /// The smallest `._` file BitMatch recognizes as macOS metadata.
    private func writeAppleDouble(_ name: String, in folder: URL) throws {
        var bytes = [UInt8](repeating: 0, count: 42)
        bytes[1] = 0x05; bytes[2] = 0x16; bytes[3] = 0x07 // magic
        bytes[5] = 0x02                                   // version 2
        bytes[25] = 1                                     // one entry
        bytes[29] = 2; bytes[33] = 38; bytes[37] = 4      // resource fork, 4 bytes at 38
        try Data(bytes).write(to: folder.appendingPathComponent(name))
    }

    private func card(_ name: String, clip: String, in folders: CoordinatorFolders) throws -> URL {
        let url = folders.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: url.appendingPathComponent(clip))
        return url
    }

    private func startCopy(_ fixture: SharedProjectFixture) async throws -> Task<Void, Never> {
        let coordinator = fixture.coordinator
        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) { await fixture.operations.starts.count == 1 })
        return run
    }

    private func finish(_ fixture: SharedProjectFixture, _ run: Task<Void, Never>) async {
        fixture.coordinator.cancelOperation()
        await fixture.operations.release()
        await run.value
        await fixture.cleanup()
    }

    /// Plant: in `enqueuePreparedSnapshot`, save `newCardSettings` instead of
    /// `cardSettings`.
    @Test(arguments: [true, false])
    func anAddedCardGetsItsOwnListOfMetadataFiles(automatic: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        let next = try card("next-card", clip: "B.ARW", in: fixture.folders)
        try writeAppleDouble("._B.ARW", in: next)
        let run = try await startCopy(fixture)

        if automatic {
            try await coordinator.enqueueAutomaticallyDetectedCardPrepared(source: next)
        } else {
            try await coordinator.enqueueInlineCardPrepared(
                source: next, destinations: [fixture.folders.primary],
                verificationMode: .standard, generateASCMHL: false)
        }
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        await finish(fixture, run)

        #expect(added?.cameraSettings.excludedAppleDoublePaths == ["._B.ARW"])
    }

    /// Listing a slow card must not hold the backup drives, so it is a drive
    /// job of its own. A file written between the two jobs shows that.
    /// Plant: in `enqueuePreparedSnapshot`, make the list in the first job.
    @Test func theMetadataListIsMadeAfterTheBackupsAreFreeAgain() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.cameraLabelSettings.label = "Typed"
        let next = try card("next-card", clip: "B.ARW", in: fixture.folders)
        let mount = DriveAccessWorker.mountKey(for: next)
        let worker = coordinator.selectionWorker
        let run = try await startCopy(fixture)
        try #require(await waitUntil(timeout: .seconds(10)) { worker.runningCount == 0 && worker.queuedCount == 0 })
        let before = DriveWorkerGate(), between = DriveWorkerGate()
        defer { before.release(); between.release() }
        let holdsFirstJob = Task { try await worker.perform(mountKey: mount, jobKey: "test.before") { before.wait() } }
        try #require(await waitUntil(timeout: .seconds(10)) { before.didEnter })

        let add = Task { try await coordinator.enqueueAutomaticallyDetectedCardPrepared(source: next) }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount == 1 })
        let holdsSecondJob = Task { try await worker.perform(mountKey: mount, jobKey: "test.between") { between.wait() } }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount == 2 })
        before.release()
        try #require(await waitUntil(timeout: .seconds(10)) { between.didEnter })
        try writeAppleDouble("._B.ARW", in: next)
        between.release()
        try await holdsFirstJob.value
        try await holdsSecondJob.value
        try await add.value
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        await finish(fixture, run)

        #expect(added?.cameraSettings.excludedAppleDoublePaths == ["._B.ARW"])
    }

    /// The Transfers sheet can close while the card is read. Whoever asked can
    /// go away; the card is still added, and a refusal waits to be shown.
    /// Plant: in `addInlineCard`, keep the task in the caller and cancel it, or
    /// drop `addCardFailure`.
    @Test(arguments: [true, false])
    func aCardIsStillAddedWhenTheSheetCloses(usable: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        let next = try card("next-card", clip: "B.ARW", in: fixture.folders)
        if !usable { try FileManager.default.removeItem(at: next.appendingPathComponent("B.ARW")) }
        let run = try await startCopy(fixture)

        let sheet = Task {
            coordinator.addInlineCard(source: next, destinations: [fixture.folders.primary],
                                      verificationMode: .standard, generateASCMHL: false)
            #expect(coordinator.isAddingInlineCard)
        }
        sheet.cancel()
        await sheet.value
        let settled = await waitUntil(timeout: .seconds(20)) { !coordinator.isAddingInlineCard }
        let waiting = coordinator.transferJournal.records.filter { $0.state == .queued }
        let failure = coordinator.addCardFailure
        await finish(fixture, run)

        #expect(settled)
        #expect(waiting.count == (usable ? 1 : 0))
        #expect((failure == nil) == usable)
    }

    /// A card that failed with another card's list can be retried.
    /// Plant: in `TransferJournal.requeue`, pass `original.cameraSettings`.
    @Test(arguments: [true, false])
    func aRetryLooksForMetadataFilesAgain(leavesThemOut: Bool) throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        try writeAppleDouble("._A.ARW", in: folders.source)
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = leavesThemOut ? ["DCIM/._other-card.mov"] : nil
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let failed = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: settings, reportSettings: .init())
        try journal.fail(id: failed, summary: "Nothing was copied")

        let retry = try journal.requeue(id: failed)

        let list = journal.records.first { $0.id == retry }?.cameraSettings.excludedAppleDoublePaths
        #expect(list == (leavesThemOut ? ["._A.ARW"] : nil))
    }

    /// Plant: in `enqueueInlineCardPrepared`, pass `cameraLabelSettings` and
    /// `reportSettings`.
    @Test func addCardUsesTheRunningTransfersChoicesNotSetups() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.cameraLabelSettings.label = "Running"
        coordinator.reportSettings.notes = "For the running card"
        let next = try card("next-card", clip: "B.ARW", in: fixture.folders)
        let run = try await startCopy(fixture)
        coordinator.cameraLabelSettings.label = "Setup"
        coordinator.reportSettings.notes = "For the card in Setup"

        try await coordinator.enqueueInlineCardPrepared(
            source: next, destinations: [fixture.folders.primary],
            verificationMode: .standard, generateASCMHL: false)
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        await finish(fixture, run)

        #expect(added?.cameraSettings.label == "Running")
        #expect(added?.reportSettings.notes == "For the running card")
    }

    /// Reading the new card takes a while, and the last copy can finish first.
    /// A copy the person stopped must not start the next card by itself.
    /// Plant: in `enqueueInlineCardPrepared`, drop `runEndedMeanwhile`.
    @Test(arguments: [true, false], [true, false])
    func aCardAddedAsTheLastCopyEndsStillStarts(asQueue: Bool, stopped: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let worker = DriveAccessWorker(useBlockingThreads: true)
        let operations = HeldPipeline()
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(), driveAccessWorker: worker)
        coordinator.verificationMode = .standard
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        coordinator.destinationURLs = [folders.primary]
        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(20)) { coordinator.transferReadiness.isReady })
        let next = try card("next-card", clip: "B.ARW", in: folders)
        let gate = DriveWorkerGate()
        defer { gate.release() }
        let holdsNextCard = Task {
            try await worker.perform(mountKey: DriveAccessWorker.mountKey(for: next), jobKey: "test.hold") { gate.wait() }
        }
        try #require(await waitUntil(timeout: .seconds(10)) { gate.didEnter })

        let run = Task {
            if asQueue {
                _ = try await coordinator.startSetupTransfersPrepared()
            } else {
                await coordinator.startOperation()
            }
        }
        try #require(await waitUntil(timeout: .seconds(20)) {
            await operations.gate.starts.count == 1 && worker.queuedCount == 0
        })
        let add = Task {
            try await coordinator.enqueueInlineCardPrepared(
                source: next, destinations: [folders.primary], verificationMode: .standard, generateASCMHL: false)
        }
        try #require(await waitUntil(timeout: .seconds(10)) { worker.queuedCount == 1 })
        if stopped { coordinator.cancelOperation() }
        await operations.gate.release()
        try await run.value
        try #require(await waitUntil(timeout: .seconds(20)) {
            !coordinator.isOperationInProgress && !coordinator.queueIsRunning
        })
        #expect(journal.records.map(\.state) == [stopped ? .cancelled : .completed])
        gate.release()
        try await holdsNextCard.value
        try await add.value

        if stopped {
            #expect(!coordinator.queueIsRunning)
            #expect(journal.records.filter { $0.state == .queued }.count == 1)
            return
        }
        #expect(await waitUntil(timeout: .seconds(20)) {
            journal.records.count == 2 && journal.records.allSatisfy { $0.state == .completed }
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        })
    }

    /// Plant: in `enqueuePreparedSnapshot`, drop the `automaticLabel` line; the
    /// added card is filed under "first A-Cam".
    @Test(arguments: [true, false])
    func anAddedCardGetsItsOwnCameraNameUnlessItWasTyped(typed: Bool) async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.sourceURL = try card("first", clip: "ACAM_0001.mov", in: fixture.folders)
        try #require(await waitUntil(timeout: .seconds(20)) {
            coordinator.cameraLabelSettings.label == "first A-Cam" && coordinator.transferReadiness.isReady
        })
        if typed { coordinator.cameraLabelSettings.label = "Mine" }
        let next = try card("second", clip: "BCAM_0001.mov", in: fixture.folders)
        let run = try await startCopy(fixture)

        try await coordinator.enqueueAutomaticallyDetectedCardPrepared(source: next)
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        await finish(fixture, run)

        #expect(added?.cameraSettings.label == (typed ? "Mine" : "second B-Cam"))
        #expect(added?.cameraSettings.labelIsAutomatic == (typed ? nil : true))
    }

    /// Plant: in `enqueuePreparedSnapshot`, look only at `labelIsAutomatic`.
    @Test func anAddedCardGetsACameraNameWhenTheFirstCardHadNone() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        #expect(coordinator.cameraLabelSettings.label.isEmpty)
        let next = try card("second", clip: "BCAM_0001.mov", in: fixture.folders)
        let run = try await startCopy(fixture)

        try await coordinator.enqueueAutomaticallyDetectedCardPrepared(source: next)
        let added = coordinator.transferJournal.records.first { $0.state == .queued }
        await finish(fixture, run)

        #expect(added?.cameraSettings.label == "second B-Cam")
        #expect(added?.cameraSettings.labelIsAutomatic == true)
    }

    /// Transfers saved by older versions have no such field.
    @Test func olderSettingsOpenWithoutTheAutomaticMark() throws {
        var settings = CameraLabelSettings(label: "FX6")
        let older = try JSONEncoder().encode(settings)
        #expect(!String(decoding: older, as: UTF8.self).contains("labelIsAutomatic"))
        #expect(try JSONDecoder().decode(CameraLabelSettings.self, from: older).labelIsAutomatic == nil)
        settings.labelIsAutomatic = true
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(CameraLabelSettings.self, from: saved).labelIsAutomatic == true)
    }
}
