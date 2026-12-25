import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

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

    /// Plant: in `enqueuePreparedSnapshot`, return `settings` instead of
    /// `settings.reviewingAppleDoubles(on: source)`.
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
