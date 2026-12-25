import Foundation
import Testing
import UIKit
@testable import BitMatch_iPad

@MainActor
struct BackgroundTimeWarningTests {
    @MainActor private final class Choice { var isOn = false }

    @Test func lowBackgroundTimeWarningFollowsTheAttentionChoice() {
        let service = IOSBackgroundTaskService()
        #expect(service.warnsAboutLowBackgroundTime)
        let choice = Choice()
        service.attentionNoticesEnabled = { choice.isOn }
        #expect(!service.warnsAboutLowBackgroundTime)
        choice.isOn = true
        #expect(service.warnsAboutLowBackgroundTime)
    }

    /// Plays the system: hands out background time and takes it back.
    @MainActor private final class FakeSystem {
        let center = NotificationCenter()
        var state = UIApplication.State.active
        var begun = 0
        var ended: [Int] = []
        var expire: (@MainActor @Sendable () -> Void)?

        func makeService() -> IOSBackgroundTaskService {
            let service = IOSBackgroundTaskService()
            // Keep the test from posting a real notification.
            service.attentionNoticesEnabled = { false }
            service.system = BackgroundTimeSystem(
                center: center,
                state: { self.state },
                remaining: { 20 },
                begin: { handler in
                    self.begun += 1
                    self.expire = handler
                    return UIBackgroundTaskIdentifier(rawValue: self.begun)
                },
                end: { self.ended.append($0.rawValue) }
            )
            return service
        }

        func returnToFront() {
            state = .active
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
    }

    /// Fails if the return is no longer watched once the time has run out,
    /// or if the warning is given only once per card.
    @Test func leavingAgainGetsNewTimeAndANewWarning() {
        let system = FakeSystem()
        let service = system.makeService()
        service.beginBackgroundTask()
        #expect(system.begun == 1)

        system.state = .background
        service.checkBackgroundTime()
        #expect(service.warnedLowBackgroundTime)
        system.expire?()
        #expect(system.ended == [1])

        system.returnToFront()
        #expect(system.begun == 2)
        #expect(!service.warnedLowBackgroundTime)

        system.state = .background
        service.checkBackgroundTime()
        #expect(service.backgroundTimeRemainingSeconds == 20)
        #expect(service.warnedLowBackgroundTime)

        service.endBackgroundTask()
        #expect(system.ended == [1, 2])
        system.returnToFront()
        #expect(system.begun == 2)
    }

    @Test func returningInTimeKeepsTheSameRequestAndWarnsAgainNextTime() {
        let system = FakeSystem()
        let service = system.makeService()
        service.beginBackgroundTask()
        system.state = .background
        service.checkBackgroundTime()
        system.returnToFront()
        #expect(system.begun == 1)
        #expect(!service.warnedLowBackgroundTime)
        service.endBackgroundTask()
    }

    @Test func aPausedCopyGetsNoWarning() {
        let system = FakeSystem()
        let service = system.makeService()
        service.isCopyPaused = { true }
        service.beginBackgroundTask()
        system.state = .background
        service.checkBackgroundTime()
        #expect(!service.warnedLowBackgroundTime)
        service.endBackgroundTask()
    }
}
