import UIKit
import XCTest
@testable import BitMatch_iPad

@MainActor
final class AlertPresentationTests: XCTestCase {
    /// A refused folder is reported just after the Files picker starts to close.
    /// Plant: in `presentAlert`, use `IOSDriverScanner.topViewController()` and
    /// return if its `presentedViewController` is being dismissed.
    func testAnAlertWaitsForAClosingPicker() async throws {
        var scene: UIWindowScene?
        try await wait {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            return scene != nil
        }
        let active = try XCTUnwrap(scene, "The test needs the app in the foreground")
        let oldKey = active.keyWindow
        let window = UIWindow(windowScene: active)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            oldKey?.makeKey()
        }
        let picker = UIViewController()
        root.present(picker, animated: false)
        try await wait { picker.viewIfLoaded?.window != nil && !picker.isBeingPresented }
        picker.dismiss(animated: true)
        XCTAssertTrue(picker.isBeingDismissed)

        await IOSPlatformManager.shared.presentAlert(title: "Can't use that folder", message: "It is on the card.")

        try await wait { root.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, "Can't use that folder")
        XCTAssertEqual(alert.message, "It is on the card.")
    }

    /// Returns after five seconds even if `condition` never holds.
    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
