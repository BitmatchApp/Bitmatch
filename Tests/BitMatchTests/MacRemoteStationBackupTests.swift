import BitMatchEngine
import XCTest
@testable import BitMatch

@MainActor
final class MacRemoteStationBackupTests: XCTestCase {
    func testAnUntickedBackupFolderStaysOfferedUnderTheSameID() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        // No pairs, so nothing listens on the network.
        let station = MacRemoteStation(coordinator: coordinator, volumes: volumes,
            loadPairs: { [] }, savePairs: { _ in })
        coordinator.destinationURLs = [folders.primary, folders.secondary]
        station.enable(alias: "Cart")
        defer { station.disable() }
        XCTAssertEqual(station.state.backups.count, 2)
        let id = try XCTUnwrap(station.state.backups.keys.first { station.state.url(forBackup: $0) == folders.primary })

        coordinator.removeDestinationFolder(folders.primary)
        XCTAssertEqual(coordinator.destinationURLs, [folders.secondary])
        XCTAssertEqual(station.state.url(forBackup: id), folders.primary)
        XCTAssertEqual(station.state.backups.count, 2)

        coordinator.destinationURLs = [folders.secondary, folders.primary]
        XCTAssertEqual(station.state.url(forBackup: id), folders.primary)
        XCTAssertEqual(station.state.backups.count, 2)
    }

    /// Plant: ask without looking at what is needed, or after Remote was turned off again.
    func testTurningRemoteOnAsksForDrivesOnlyWhileAccessIsMissing() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        for sandboxed in [false, true] {
            let volumes = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false, isSandboxed: sandboxed)
            var looked = 0
            // Never let the panel open in a test: Remote is off again by then.
            await volumes.requestVolumeAccessIfStillNeeded(when: { looked += 1; return false }, explain: { _ in XCTFail("asked") })
            XCTAssertEqual(looked, sandboxed ? 1 : 0)
        }
    }

    func testAFolderOnAnExternalDriveIsOfferedOnlyWhileTheDriveIsDetected() {
        let folder = URL(fileURLWithPath: "/Volumes/BitMatch Fixture/Day 3")
        let drive = URL(fileURLWithPath: "/Volumes/BitMatch Fixture")
        XCTAssertTrue(MacRemoteStation.staysOffered(folder, drives: [drive]))
        XCTAssertFalse(MacRemoteStation.staysOffered(folder, drives: []))
        XCTAssertFalse(MacRemoteStation.staysOffered(folder, drives: [URL(fileURLWithPath: "/Volumes/BitMatch")]))
        // A drive that has gone does not keep itself listed.
        XCTAssertFalse(MacRemoteStation.staysOffered(drive, drives: []))
    }

    func testUntickedFoldersWithTheSameNameNeverShareALabel() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let first = folders.primary.appendingPathComponent("Cards", isDirectory: true)
        let second = folders.secondary.appendingPathComponent("Cards", isDirectory: true)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL), defaults: folders.defaults)
        let station = MacRemoteStation(coordinator: coordinator,
            volumes: MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false),
            loadPairs: { [] }, savePairs: { _ in })
        coordinator.destinationURLs = [first, second]
        station.enable(alias: "Cart")
        defer { station.disable() }
        func labels() -> [String] {
            RemoteSnapshotBuilder(surface: coordinator, host: station.state, hostName: "Cart",
                                  session: SessionID()).snapshot(now: Date()).backups.map(\.name)
        }
        XCTAssertEqual(labels().count, 2)
        XCTAssertEqual(Set(labels()).count, 2)

        // The remaining folder is the selected one, so the row is not a guess.
        coordinator.removeDestinationFolder(first)
        XCTAssertEqual(labels(), ["Cards"])
        XCTAssertEqual(station.state.backups.keys.compactMap { station.state.url(forBackup: $0) }, [second])

        coordinator.removeDestinationFolder(second)
        XCTAssertEqual(labels(), ["Cards"])

        // Clearing both at once leaves nothing to tell them apart.
        coordinator.destinationURLs = [first, second]
        coordinator.destinationURLs = []
        XCTAssertEqual(labels(), [])
    }

    func testTheSameFolderNameIsAmbiguousOnlyOnTheSameDrive() {
        let folder = URL(fileURLWithPath: "/Volumes/BitMatch A/Day 1/Cards")
        func other(_ path: String, _ name: String = "Cards") -> [(name: String, url: URL)] {
            [(name: "Cards", url: folder), (name: name, url: URL(fileURLWithPath: path))]
        }
        XCTAssertTrue(MacRemoteStation.isAmbiguous(folder, among: other("/Volumes/BitMatch A/Day 2/Cards")))
        XCTAssertFalse(MacRemoteStation.isAmbiguous(folder, among: other("/Volumes/BitMatch B/Day 1/Cards")))
        XCTAssertFalse(MacRemoteStation.isAmbiguous(folder, among: other("/Users/Shared/Cards")))
        XCTAssertFalse(MacRemoteStation.isAmbiguous(folder, among: other("/Volumes/BitMatch A/Day 2/Audio", "Audio")))
    }
}
