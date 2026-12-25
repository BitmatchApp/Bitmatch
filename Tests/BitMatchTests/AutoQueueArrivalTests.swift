import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// "Add it to the queue while copying" is about cards plugged in during the
/// copy, not about every card that happens to be connected.
@MainActor
@Suite(.serialized)
struct AutoQueueArrivalTests {
    private func volume(_ name: String, in folders: CoordinatorFolders) throws -> ConnectedDrivesPresentation.Volume {
        let url = folders.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ConnectedDrivesPresentation.Volume(
            name: name, url: url, totalBytes: 64, freeBytes: 32,
            isRemovable: true, isInternal: false, volumeID: name + "-id", cameraName: "Camera")
    }

    /// Plant: in `autoQueueCandidates`, drop the `arrivedVolumeIDs` check, or
    /// the check of the card in Setup.
    @Test func onlyACardPluggedInDuringTheCopyIsQueued() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        let model = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        model.volumeMonitor = VolumeMonitorService(
            testMountedPathsReader: { [] }, testIdentityReader: { _ in nil })
        let leftAlone = try volume("left-alone", in: fixture.folders)
        let arrived = try volume("arrived", in: fixture.folders)
        let chosen = try volume("chosen", in: fixture.folders)
        let all = [leftAlone, arrived, chosen]
        func offered() -> [URL] {
            coordinator.autoQueueCandidates(
                volumes: all, arrivedVolumeIDs: model.arrivedDuringRunVolumeIDs).map(\.url)
        }
        model.handleConnectedVolumesUpdate([leftAlone])

        let run = Task { await coordinator.startOperation() }
        try #require(await waitUntil(timeout: .seconds(20)) { await fixture.operations.starts.count == 1 })
        #expect(offered().isEmpty)
        model.handleConnectedVolumesUpdate(all)
        #expect(model.arrivedDuringRunVolumeIDs == ["arrived-id", "chosen-id"])
        #expect(Set(offered()) == [arrived.url, chosen.url])
        coordinator.sourceURL = chosen.url
        #expect(offered() == [arrived.url])
        model.handleConnectedVolumesUpdate([leftAlone, chosen])
        #expect(model.arrivedDuringRunVolumeIDs == ["chosen-id"])

        coordinator.cancelOperation()
        await fixture.operations.release()
        await run.value
        // The next copy starts with a clean list.
        #expect(await waitUntil(timeout: .seconds(10)) { model.arrivedDuringRunVolumeIDs.isEmpty })
        await fixture.cleanup()
    }
}
