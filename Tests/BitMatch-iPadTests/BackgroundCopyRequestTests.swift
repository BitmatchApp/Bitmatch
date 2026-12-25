import Foundation
import Testing
import UIKit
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
        defer {
            service.endOperation()
            #expect(service.backgroundTimeRemainingSeconds == nil)
            #expect(!service.isInBackground)
        }
        #expect(service.backgroundTimeRemainingSeconds == nil)
        #expect(!service.isInBackground)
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

    @Test func gracePeriodOnlyReadsUIKitDuringAnEligibleBackgroundTask() {
        var reads = 0
        func sample(_ state: UIApplication.State, requested: Bool = true, continued: Bool = false,
                    value: TimeInterval = 28) -> TimeInterval? {
            IOSBackgroundTaskService.gracePeriodRemaining(
                state: state, hasForegroundRequest: requested, continuedRunning: continued
            ) {
                reads += 1
                return value
            }
        }
        #expect(sample(.active) == nil)
        #expect(sample(.inactive) == nil)
        #expect(sample(.background, requested: false) == nil)
        #expect(sample(.background, continued: true) == nil)
        #expect(reads == 0)
        #expect(sample(.background) == 28)
        #expect(reads == 1)
        for seconds in [Double.greatestFiniteMagnitude, .nan, .infinity, -2, 0] {
            #expect(sample(.background, value: seconds) == nil)
        }
    }

    @Test func systemProgressDropsInvalidFractionsAndReservesCompletion() {
        for value in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -0.1, 1.1] {
            #expect(IOSBackgroundTaskService.continuedUnits(value) == nil)
        }
        #expect(IOSBackgroundTaskService.continuedUnits(0) == 0)
        #expect(IOSBackgroundTaskService.continuedUnits(0.5) == 500)
        #expect(IOSBackgroundTaskService.continuedUnits(1) == 999)
    }

    @MainActor private final class Pauses { var count = 0 }

    /// Fails if the end of the extended time no longer pauses the copy, or
    /// pauses one that is still on screen.
    @Test(arguments: [UIApplication.State.background, .inactive, .active])
    func endedExtendedTimePausesTheCopyUnlessBitMatchIsInFront(state: UIApplication.State) async {
        let service = IOSBackgroundTaskService()
        let pauses = Pauses()
        service.pauseCopy = { pauses.count += 1; return .copyPaused }
        service.system.state = { state }
        service.continuedTaskIdentifier = "current"
        service.continuedProcessingState = .running

        await service.continuedTaskDidExpire(identifier: "earlier")
        #expect(pauses.count == 0)
        #expect(service.continuedProcessingState == .running)

        await service.continuedTaskDidExpire(identifier: "current")
        #expect(pauses.count == (state == .active ? 0 : 1))
        #expect(service.continuedProcessingState == .expired)
    }

    /// Without `@Sendable` on the handler this does not compile, or stops
    /// the app when the handler runs off the main thread.
    @Test func theEndOfExtendedTimeMayArriveOnAnyThread() async throws {
        let service = IOSBackgroundTaskService()
        let pauses = Pauses()
        service.pauseCopy = { pauses.count += 1; return .copyPaused }
        service.system.state = { .background }
        service.continuedTaskIdentifier = "current"
        service.continuedProcessingState = .running

        DispatchQueue.global().async(execute: service.expirationHandler(for: "current"))

        for _ in 0..<500 where pauses.count == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pauses.count == 1)
        #expect(service.continuedProcessingState == .expired)
    }

    @Test func aPausedCopyIsNotReportedAsDone() {
        let end = IOSBackgroundTaskService.continuedCompletion(.copyPaused)
        #expect(!end.success)
        #expect(end.subtitle == "Copy paused. Open BitMatch to resume.")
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
