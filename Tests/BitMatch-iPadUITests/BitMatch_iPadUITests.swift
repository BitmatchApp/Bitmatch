//
//  BitMatch_iPadUITests.swift
//  BitMatch-iPadUITests
//
//  Created by Mike Cerisano on 8/28/25.
//

import XCTest

final class BitMatch_iPadUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    private func openRemote(_ app: XCUIApplication) {
        let remote = app.buttons["Remote"]
        let menu = app.buttons["taskMenu"]
        let entry = app.buttons.matching(NSPredicate(format: "identifier == 'taskMenu' OR label == 'Remote'")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        if menu.exists {
            XCTAssertFalse(remote.exists, "Compact layouts should have only one Remote entry in the task menu")
            menu.tap()
        }
        XCTAssertTrue(remote.waitForExistence(timeout: 5))
        remote.tap()
        XCTAssertTrue(app.navigationBars["BitMatch Remote"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testTaskNavigationReturnsToCopyWithoutDuplicateControls() {
        let app = XCUIApplication()
        app.launch()
        let menu = app.buttons["taskMenu"]
        let remote = app.buttons["Remote"]
        let entry = app.buttons.matching(NSPredicate(format: "identifier == 'taskMenu' OR label == 'Remote'"))
        XCTAssertTrue(entry.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(entry.count, 1)

        for (task, marker) in [("Check", "Check does not change your files."),
                               ("Master Report", "Daily transfer report"),
                               ("Copy & Verify", "One-time")] {
            let compact = menu.exists
            if compact {
                XCTAssertFalse(remote.exists)
                menu.tap()
                XCTAssertTrue(remote.waitForExistence(timeout: 5))
                if task == "Check" {
                    for name in ["Copy & Verify", "Check", "Master Report", "Remote"] {
                        // The title and the selected menu item have the same label.
                        let option = app.buttons.matching(NSPredicate(
                            format: "label == %@ AND identifier != 'taskMenu'", name))
                        XCTAssertEqual(option.count, 1)
                        XCTAssertTrue(option.firstMatch.isHittable, "Missing task in the open menu: \(name)")
                    }
                    let shot = XCTAttachment(screenshot: app.screenshot())
                    shot.name = "mobile-navigation-menu"
                    shot.lifetime = .keepAlways
                    add(shot)
                }
            }
            let destination = app.buttons[task]
            XCTAssertTrue(destination.isHittable)
            destination.tap()
            if compact {
                XCTAssertTrue(remote.waitForNonExistence(timeout: 5))
                XCTAssertEqual(menu.label, task)
            }
            let content = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", marker))
            XCTAssertTrue(content.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(entry.count, 1)
        }
    }

    @MainActor
    func testRemoteOpensAndReturnsToLocalSetup() throws {
        let app = XCUIApplication()
        app.launch()
        openRemote(app)
        XCTAssertTrue(app.secureTextFields["Invitation from the Mac"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["BitMatch Remote"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["taskMenu"].exists || app.buttons["Remote"].exists)
    }

    @MainActor
    private func checkLiveConnection(_ app: XCUIApplication) {
        let open = app.buttons["remoteConnectionTest"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let check = app.buttons["Check connection"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        let reply = app.descendants(matching: .any)["remoteCheckReply"].firstMatch
        XCTAssertFalse(reply.exists)
        check.tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 12))
        app.buttons["Done"].tap()
        XCTAssertTrue(check.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testPairedMacCopy() async throws {
        #if targetEnvironment(simulator)
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_INVITATION_FILE"], !path.isEmpty else {
            throw XCTSkip("Requires the companion Mac station walkthrough.")
        }
        #else
        // A device cannot read the Mac's private readiness directory. Only
        // the isolated cart runner may receive a short-lived invitation.
        guard Bundle.main.bundleIdentifier == "BitMatchiOS.BitMatch-iPad.CartTestUITests.xctrunner",
              let invitation = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_INVITATION"],
              !invitation.isEmpty else {
            throw XCTSkip("Requires the isolated physical cart runner and a Mac invitation.")
        }
        #endif
        let app = XCUIApplication()
        app.launch()
        openRemote(app)
        let code = app.secureTextFields["Invitation from the Mac"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        code.tap()
        #if targetEnvironment(simulator)
        // The simulator and Mac test share a private temporary directory.
        // Signal only once the secure field is ready for the timed code.
        let file = URL(fileURLWithPath: path)
        try Data().write(to: file.appendingPathExtension("ready"), options: .withoutOverwriting)
        let deadline = ContinuousClock.now + .seconds(60)
        while !FileManager.default.fileExists(atPath: path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let invitation = try String(contentsOf: file, encoding: .utf8)
        #endif
        guard invitation.utf8.count == 32, invitation.allSatisfy(\.isHexDigit) else {
            return XCTFail("Invalid Mac invitation")
        }
        code.typeText(invitation)
        app.buttons["Pair"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // Never accept an unrelated permission alert on the device.
        let localNetwork = NSPredicate(format: "label CONTAINS[c] %@", "local network")
        let systemAllow = system.alerts.containing(localNetwork).buttons["Allow"]
        let appAllow = app.alerts.containing(localNetwork).buttons["Allow"]
        if systemAllow.waitForExistence(timeout: 3) { systemAllow.tap() }
        else if appAllow.exists { appAllow.tap() }
        let start = app.buttons["Start copy on Mac"]
        // A two-target warning can push Start beyond the lazy iPhone
        // form. Use live station identity to check connection instead.
        let status = app.descendants(matching: .any)["remoteConnectionStatus"].firstMatch
        let connected = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "remoteConnectionStatus", "Connected to Cart walkthrough")
        ).firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 20))
        let lostReply = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_DROP_START_REPLY"] == "1"
        // The loss fixture needs its first command to be Start.
        if !lostReply {
            checkLiveConnection(app)
            // The full-screen cart should show the live Mac even with no
            // transfer running. Opening it must never start a transfer.
            let cart = app.buttons["remoteCartDisplay"]
            XCTAssertTrue(cart.waitForExistence(timeout: 5))
            cart.tap()
            XCTAssertTrue(app.navigationBars["Cart display"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["Standing by"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Start copy on Mac"].exists)
            // Relaunch before any Start, while the controller is still in
            // Remote. Pairing and the chosen destination must both survive.
            app.terminate()
            app.launch()
            XCTAssertTrue(connected.waitForExistence(timeout: 15),
                          "A paired cart controller should reopen in Remote")
        }
        app.buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["BitMatch Remote"].waitForNonExistence(timeout: 5))
        openRemote(app)
        XCTAssertTrue(connected.waitForExistence(timeout: 15),
                      "Reopen should reconnect without a new invitation. Status: " + (status.exists ? status.label : "absent"))
        XCTAssertEqual(status.label, "Connected to Cart walkthrough")
        let folderPreview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "New backup folder card-02")).firstMatch
        XCTAssertTrue(folderPreview.waitForExistence(timeout: 12))
        // The fixture uses sibling folders. Some hosts cannot resolve their
        // drive identity, but any warning must identify both selections.
        if folderPreview.label.contains("appear to be on the same drive") {
            XCTAssertTrue(folderPreview.label.contains("Shoot (Backup 1) and Shoot (Backup 2)"))
            XCTAssertTrue(folderPreview.label.contains("they count as one backup"))
        }
        for number in 1...2 {
            let choice = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Shoot · Backup \(number)")).firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            XCTAssertTrue(choice.isSelected)
        }
        for _ in 0..<3 where !start.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(start.isHittable)
        start.tap()
        if ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_CHANGE_PLAN"] == "1" {
            let declined = app.alerts["Review before starting"]
            XCTAssertTrue(declined.waitForExistence(timeout: 12))
            declined.buttons["OK"].tap()
            XCTAssertTrue(declined.waitForNonExistence(timeout: 5))
            XCTAssertTrue(start.isEnabled)
            start.tap()
        }
        let reconnecting = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "remoteConnectionStatus", "Reconnecting to Cart walkthrough…")
        ).firstMatch
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 15))
        XCTAssertFalse(start.exists)
        let history = app.buttons["Mac transfer history"]
        XCTAssertTrue(history.waitForExistence(timeout: 40))
        XCTAssertEqual(status.label, "Connected to Cart walkthrough")
        #if DEBUG
        checkLiveConnection(app)
        #endif
        // On reconnect, the last result should be in view before the
        // operator scrolls through the Mac's source and backup settings.
        let receiver = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_PARASHOOT"]
        let result = app.staticTexts["remoteLastTransferMessage"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.isHittable)
        XCTAssertTrue(result.label.contains("Verified at transfer"))
        if receiver == "timeout" {
            XCTAssertTrue(result.label.contains("ParaShoot check timed out. Nothing sent."))
            XCTAssertFalse(result.label.contains("Request sent to ParaShoot"))
        } else if receiver == "1" {
            XCTAssertTrue(result.label.contains("Request sent to ParaShoot"))
        } else {
            XCTAssertFalse(result.label.contains("ParaShoot"))
        }
        let warning = app.staticTexts["remoteStartUnconfirmed"]
        if lostReply {
            for _ in 0..<3 where !warning.exists { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(warning.waitForExistence(timeout: 10))
            // The review rows push Start below the iPhone's lazy form viewport.
            for _ in 0..<4 where !start.exists { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(start.waitForExistence(timeout: 5))
            XCTAssertFalse(start.isEnabled)
            let review = app.buttons["Review Mac history"]
            XCTAssertTrue(review.waitForExistence(timeout: 5))
            review.tap()
        } else {
            XCTAssertFalse(warning.exists)
            history.tap()
        }
        XCTAssertTrue(app.buttons["Export report"].waitForExistence(timeout: 15))
        app.buttons["Done"].tap()
        if lostReply {
            let reviewed = app.buttons["I’ve checked the Mac"]
            for _ in 0..<4 where !reviewed.isHittable { app.swipeUp() }
            reviewed.tap()
            XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        }
        let forget = app.buttons["Forget this Mac"]
        for _ in 0..<6 where !forget.isHittable { app.swipeUp() }
        forget.tap()
        let confirm = app.buttons["Forget"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 5))
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
