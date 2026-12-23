import Foundation
import Testing
@testable import BitMatch_iPad

@MainActor
struct BackgroundTimeWarningTests {
    @Test func lowBackgroundTimeWarningFollowsTheAttentionChoice() {
        let service = IOSBackgroundTaskService()
        #expect(service.warnsAboutLowBackgroundTime)
        var enabled = false
        service.attentionNoticesEnabled = { enabled }
        #expect(!service.warnsAboutLowBackgroundTime)
        enabled = true
        #expect(service.warnsAboutLowBackgroundTime)
    }
}
