import AppKit
import Foundation
import SwiftUI
import Testing
import BitMatchEngine
@testable import BitMatch

/// One switch stands for two saved values: watch for cards, and choose one.
@MainActor
@Suite(.serialized)
struct PluggedInCardSwitchTests {
    private func makeController(_ shared: SharedAppCoordinator) -> MacCameraAutoSourceController {
        let detection = CameraCardDetectionService()
        detection.listVolumes = { [] }
        detection.volumeEventCenter = NotificationCenter()
        return MacCameraAutoSourceController(shared: shared, detectionService: detection, startMonitoring: false,
                                             testNotificationCenter: NotificationCenter())
    }

    /// Plant: in `setChoosesPluggedInCard`, leave out `autoPopulateSource`.
    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func theSwitchIsOnOnlyWhenACardWouldBeChosen(detects: Bool, chooses: Bool) throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let shared = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
                                          transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
                                          projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        shared.reportSettings.enableAutoCameraDetection = detects
        shared.reportSettings.autoPopulateSource = chooses
        let controller = makeController(shared)
        let isOn = shared.reportSettings.choosesPluggedInCard
        #expect(isOn == (detects && chooses))
        if detects { controller.detectionService.startMonitoring() }

        // The value it shows already: nothing changes.
        controller.setChoosesPluggedInCard(isOn)
        #expect(shared.reportSettings.enableAutoCameraDetection == detects)
        #expect(shared.reportSettings.autoPopulateSource == chooses)
        #expect(controller.detectionService.isMonitoring == detects)

        for on in [!isOn, isOn] {
            controller.setChoosesPluggedInCard(on)
            #expect(shared.reportSettings.enableAutoCameraDetection == on)
            #expect(shared.reportSettings.autoPopulateSource == on)
            #expect(controller.detectionService.isMonitoring == on)
        }
        controller.detectionService.stopMonitoring()
    }

    /// An edit fills in the queued card's values. With Settings open, that
    /// once stopped the watching for new cards.
    /// Plant: call `toggleCameraDetection` from an `.onChange` of the saved
    /// value on `CardsPage`.
    @Test func anEditDoesNotStopTheWatching() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: false, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.enableAutoCameraDetection = false
        let queuedID = try await coordinator.enqueueSelectionPrepared()
        let controller = makeController(coordinator)
        controller.setChoosesPluggedInCard(true)
        #expect(controller.detectionService.isMonitoring)

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: CardsPage(
            coordinator: coordinator, cameraAutoSource: controller,
            volumeAccess: MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)))
        window.orderFrontRegardless()
        func settle() async throws {
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        try await coordinator.editSetupTransferPrepared(id: queuedID)
        #expect(!coordinator.reportSettings.enableAutoCameraDetection)
        try await settle()
        #expect(controller.detectionService.isMonitoring)

        coordinator.cancelSetupTransferEdit()
        try await settle()
        #expect(coordinator.reportSettings.choosesPluggedInCard)
        #expect(controller.detectionService.isMonitoring)
        controller.detectionService.stopMonitoring()
    }

    /// Plant: ask whenever access is missing.
    @Test func accessIsAskedForOnlyWhenSomethingNeedsIt() {
        for bits in 0..<8 {
            let needs = bits & 1 != 0, chooses = bits & 2 != 0, queues = bits & 4 != 0
            #expect(CardsPage.asksForAccess(needsDriveAccess: needs, choosesCard: chooses, queuesCards: queues)
                == (needs && (chooses || queues)))
            #expect(ConnectionsPage.asksForAccess(needsDriveAccess: needs, isOn: chooses) == (needs && chooses))
        }
    }
}
