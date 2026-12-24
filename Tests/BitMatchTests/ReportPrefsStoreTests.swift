import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

struct ReportPrefsStoreTests {
    /// Settings has no switch for this any more: nothing ever read it. What
    /// somebody chose stays saved, so an older version still finds it.
    /// Plant: in `ReportPrefs.init(from:)`, always read it as true.
    @Test func anUnusedNotificationChoiceIsKept() throws {
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReportPrefsStore(defaults: defaults)
        store.save(ReportPrefs(showCameraDetectionNotifications: false))
        var prefs = store.load()
        prefs.clientName = "Northlight Films"
        store.save(prefs)
        #expect(!store.load().showCameraDetectionNotifications)
    }
}
