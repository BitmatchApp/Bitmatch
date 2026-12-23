import Foundation
import Testing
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
}
