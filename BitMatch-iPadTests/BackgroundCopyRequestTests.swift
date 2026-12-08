import Foundation
import Testing
@testable import BitMatch_iPad

/// The request for extended background time depends on Info.plist entries
/// that no compiler checks; a mismatch only shows as a refusal at run time.
@MainActor
struct BackgroundCopyRequestTests {
    @Test func infoPlistPermitsTheTransferTaskIdentifier() throws {
        let permitted = try #require(
            Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        #expect(permitted == [IOSBackgroundTaskService.continuedTaskIdentifierPrefix + ".*"])
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(modes.contains("processing"))
    }

    @Test func systemAcceptsTheRequestWhileTheAppIsInFront() async throws {
        let service = IOSBackgroundTaskService.shared
        service.beginOperation(estimatedFiles: 3)
        defer { service.endOperation() }
        guard #available(iOS 26.0, *) else {
            #expect(service.continuedProcessingState == .unavailable)
            return
        }
        let state = service.continuedProcessingState
        #if targetEnvironment(simulator)
        // The Simulator has no background task scheduler: it refuses every
        // request as unavailable. Only a device can show acceptance.
        if case .refused = state { return }
        #endif
        #expect(state == .submitted || state == .running, "state: \(state)")
    }

    @Test func subtitleCountsFiles() {
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 0, total: 1) == "0 of 1 file")
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 9, total: 4) == "4 of 4 files")
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 0, total: 0) == "Copying")
    }
}
