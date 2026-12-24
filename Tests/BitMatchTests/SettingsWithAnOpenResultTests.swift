import AppKit
import Foundation
import SwiftUI
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
@Suite(.serialized)
struct SettingsWithAnOpenResultTests {
    /// Opening an old result shows its verification mode in Setup. An open
    /// Settings page must not save that as the person's own choice.
    /// Plant: in `TransfersPage`, call `saveVerificationMode()` when the
    /// picker's mode changes.
    @Test func anOpenTransfersPageDoesNotSaveTheResultsMode() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .thorough
        let history = coordinator.transferJournal
        let old = try history.enqueue(
            sourceURL: fixture.folders.source, destinationURLs: [fixture.folders.primary], verificationMode: .paranoid,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try history.fail(id: old, summary: "Reader stopped", reason: .sourceReadFailed)

        let paneKey = SettingsPane.savedNameKey
        let paneBefore = UserDefaults.standard.string(forKey: paneKey)
        defer { UserDefaults.standard.set(paneBefore, forKey: paneKey) }
        UserDefaults.standard.set(SettingsPane.transfers.rawValue, forKey: paneKey)
        let environment = MacAppEnvironment.makeForTesting(coordinator: coordinator)
        let page = PreferencesWindow(coordinator: coordinator, cameraAutoSource: environment.cameraAutoSource,
                                     volumeAccess: environment.volumeAccess,
                                     updater: UpdaterController(coordinator: coordinator), router: SettingsRouter())
            .environmentObject(environment.remoteStation)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page)
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))

        coordinator.reviewQueuedTransfer(old)
        #expect(coordinator.verificationMode == .paranoid)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.folders.defaults.string(forKey: "lastVerificationMode") == VerificationMode.thorough.rawValue)

        coordinator.startNewTransfer()
        #expect(coordinator.verificationMode == .thorough)
        // The person's own change is still saved.
        coordinator.verificationMode = .standard
        #expect(fixture.folders.defaults.string(forKey: "lastVerificationMode") == VerificationMode.standard.rawValue)
    }
}
