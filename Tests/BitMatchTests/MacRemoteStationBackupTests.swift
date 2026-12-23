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

    func testAFolderOnAnExternalDriveIsOfferedOnlyWhileTheDriveIsDetected() {
        let folder = URL(fileURLWithPath: "/Volumes/BitMatch Fixture/Day 3")
        let drive = URL(fileURLWithPath: "/Volumes/BitMatch Fixture")
        XCTAssertTrue(MacRemoteStation.staysOffered(folder, drives: [drive]))
        XCTAssertFalse(MacRemoteStation.staysOffered(folder, drives: []))
        XCTAssertFalse(MacRemoteStation.staysOffered(folder, drives: [URL(fileURLWithPath: "/Volumes/BitMatch")]))
        // A drive that has gone does not keep itself listed.
        XCTAssertFalse(MacRemoteStation.staysOffered(drive, drives: []))
    }
}
