import Foundation
import Testing
@testable import BitMatch

@MainActor
struct LowBatteryPauseTests {
    /// A running operation whose automatic pause really pauses it.
    private func runningService() -> OperationStateService {
        let service = OperationStateService()
        service.automaticPauseHandler = { [weak service] reason in
            service?.pauseOperation(reason: reason, currentProgress: nil)
        }
        service.startOperation(
            id: UUID(), sourceURL: URL(fileURLWithPath: "/tmp/card"),
            destinationURLs: [URL(fileURLWithPath: "/tmp/backup")], totalFiles: 1, totalBytes: 1
        )
        return service
    }

    @Test func pausesOnceOnALowBatteryAndRespectsResume() {
        let service = runningService()
        service.batteryChanged(level: 0.16, isPowered: false)
        #expect(!service.currentState.isPaused)
        service.batteryChanged(level: 0.14, isPowered: false)
        #expect(service.currentState.isPaused)

        #expect(service.resumeOperation())
        service.adopt(.inProgress)
        service.batteryChanged(level: 0.13, isPowered: false)
        #expect(!service.currentState.isPaused)
    }

    @Test func neverPausesWhileCharging() {
        let service = runningService()
        service.batteryChanged(level: 0.05, isPowered: true)
        #expect(!service.currentState.isPaused)
        // Unplugged again while still low: this is a new discharge.
        service.batteryChanged(level: 0.05, isPowered: false)
        #expect(service.currentState.isPaused)
    }

    @Test func chargingEndsAnEarlierChoiceToResume() {
        let service = runningService()
        service.batteryChanged(level: 0.14, isPowered: false)
        #expect(service.resumeOperation())
        service.adopt(.inProgress)
        service.batteryChanged(level: 0.14, isPowered: true)
        #expect(!service.currentState.isPaused)
        service.batteryChanged(level: 0.14, isPowered: false)
        #expect(service.currentState.isPaused)
    }

    @Test func anUnknownLevelDoesNothingAndUnknownPowerStillPauses() {
        let service = runningService()
        service.batteryChanged(level: -1, isPowered: nil)
        #expect(!service.currentState.isPaused)
        service.batteryChanged(level: 0.1, isPowered: nil)
        #expect(service.currentState.isPaused)
    }
}
