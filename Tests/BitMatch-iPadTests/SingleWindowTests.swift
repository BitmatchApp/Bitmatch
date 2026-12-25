import Foundation
import Testing
import UIKit
@testable import BitMatch_iPad

/// Screens, pickers and notices expect one window, so the app allows one.
/// The setting lives in the Info.plist, which no compiler checks.
@MainActor
struct SingleWindowTests {
    @Test func builtAppAllowsOneWindow() throws {
        let manifest = try #require(
            Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == false)
        #expect(!UIApplication.shared.supportsMultipleScenes)
    }

    /// iOS may drop the window while a copy runs, then build a new one.
    /// Plant: in `ContentView.init`, use `SharedAppCoordinator()` again.
    @Test func aRebuiltWindowKeepsTheSameCoordinator() {
        #expect(ContentView().coordinator === ContentView().coordinator)
    }

    /// Full screen only would also remove Split View beside other apps.
    @Test func builtAppStillSharesTheScreenWithOtherApps() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "UIRequiresFullScreen") as? Bool != true)
    }
}
