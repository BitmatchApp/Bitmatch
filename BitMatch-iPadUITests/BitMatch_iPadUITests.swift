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
    func testRemoteOpensAndReturnsToLocalSetup() throws {
        let app = XCUIApplication()
        app.launch()
        let remote = app.buttons["Remote"]
        XCTAssertTrue(remote.waitForExistence(timeout: 10))
        remote.tap()
        XCTAssertTrue(app.navigationBars["BitMatch Remote"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["Invitation from the Mac"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(remote.waitForExistence(timeout: 5))
    }

    @MainActor
    func testPairedMacCopy() throws {
        guard let invitation = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_INVITATION"] else {
            throw XCTSkip("Requires the companion Mac station walkthrough.")
        }
        let app = XCUIApplication()
        app.launch()
        app.buttons["Remote"].tap()
        let code = app.secureTextFields["Invitation from the Mac"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        code.tap()
        code.typeText(invitation)
        app.buttons["Pair"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if system.alerts.buttons["Allow"].waitForExistence(timeout: 3) { system.alerts.buttons["Allow"].tap() }
        if app.alerts.buttons["Allow"].exists { app.alerts.buttons["Allow"].tap() }
        let start = app.buttons["Start copy on Mac"]
        XCTAssertTrue(start.waitForExistence(timeout: 20), app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " · "))
        let status = app.descendants(matching: .any)["remoteConnectionStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Connected to Cart walkthrough")
        app.buttons["Close"].tap()
        app.buttons["Remote"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 15), "The saved pair should reconnect without a new invitation.")
        XCTAssertEqual(status.label, "Connected to Cart walkthrough")
        let folderPreview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "New backup folder card-02")).firstMatch
        XCTAssertTrue(folderPreview.waitForExistence(timeout: 12))
        start.tap()
        let reconnecting = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "remoteConnectionStatus", "Reconnecting to Cart walkthrough…")
        ).firstMatch
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 15))
        XCTAssertFalse(start.exists)
        let history = app.buttons["Mac transfer history"]
        XCTAssertTrue(history.waitForExistence(timeout: 40))
        XCTAssertEqual(status.label, "Connected to Cart walkthrough")
        let lostReply = ProcessInfo.processInfo.environment["BITMATCH_REMOTE_UI_DROP_START_REPLY"] == "1"
        let warning = app.staticTexts["remoteStartUnconfirmed"]
        if lostReply {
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
