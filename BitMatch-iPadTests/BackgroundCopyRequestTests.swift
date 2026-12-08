import Foundation
import Testing
@testable import BitMatch_iPad
import BitMatchEngine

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
        // On a device the system starts the task shortly after accepting it.
        for _ in 0..<100 where service.continuedProcessingState == .submitted {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(service.continuedProcessingState == .running, "state: \(service.continuedProcessingState)")
        for files in [1, 2] {
            service.updateProgress(OperationProgress(overallProgress: Double(files) / 3, currentFile: "clip.mov",
                                                     filesProcessed: files, totalFiles: 3,
                                                     currentStage: .copying, speed: nil))
        }
        #expect(service.continuedProcessingState == .running)
    }

    @Test func subtitleCountsFiles() {
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 0, total: 1) == "0 of 1 file")
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 9, total: 4) == "4 of 4 files")
        #expect(IOSBackgroundTaskService.continuedSubtitle(done: 0, total: 0) == "Copying")
        // Only a verified copy may end as finished.
        #expect(IOSBackgroundTaskService.continuedCompletion(.verified).success)
        #expect(IOSBackgroundTaskService.continuedCompletion(.copiedNotVerified).subtitle.hasPrefix("Copied, not verified"))
        let unfinished = IOSBackgroundTaskService.continuedCompletion(.notFinished)
        #expect(!unfinished.success)
        #expect(unfinished.subtitle.hasPrefix("Not finished"))
    }
}
