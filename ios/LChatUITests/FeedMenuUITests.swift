import XCTest

// The long-press message menu, driven with REAL synthesized touches in the
// simulator (2026-07-21): every code-level harness passed while the device
// press stayed dead, so the gesture itself must be exercised. Runs against
// the local dev server — pass TEST_RUNNER_DEV_LINK (the dev sign-in link
// from .lchat-dev.json) on the xcodebuild invocation; without it the test
// skips.
final class FeedMenuUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLongPressOpensMenuAndReacts() throws {
        let env = ProcessInfo.processInfo.environment
        guard let link = env["DEV_LINK"], !link.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_DEV_LINK to the dev server sign-in link.")
        }

        let app = XCUIApplication()
        // The DEBUG dev-join door (AppState.init): an empty install joins
        // the dev space natively from this link before first paint.
        app.launchEnvironment["LCHAT_DEV_JOIN"] = link
        app.launch()

        // Open the dev-seeded group ("Dev chat" — lchat-dev-up's fixture).
        let row = app.staticTexts["Dev chat"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25), "Dev chat not in thread list")
        shot(app, "menu-01-threads")
        row.tap()

        // The dev seed plants a welcome message — press that bubble (no
        // composer/keyboard in the loop; sim keyboards are flaky).
        let bubble = app.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", "seeded by lchat-dev-up"))
            .firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 20), "seeded bubble never rendered")
        shot(app, "menu-02-feed")

        // THE press. The owned menu's reaction palette is the verdict.
        bubble.press(forDuration: 0.8)
        let react = app.buttons["React 👍"].firstMatch
        let appeared = react.waitForExistence(timeout: 5)
        shot(app, appeared ? "menu-03-open" : "menu-03-DEAD")
        XCTAssertTrue(appeared, "long-press did not open the menu")

        // React, and the overlay must dismiss.
        react.tap()
        Thread.sleep(forTimeInterval: 0.6)
        shot(app, "menu-04-after-react")
        XCTAssertFalse(app.buttons["React ❤️"].firstMatch.exists,
                       "menu overlay did not dismiss after reacting")

        // A second press on the same bubble reopens it (repeatability).
        bubble.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["React 😂"].firstMatch.waitForExistence(timeout: 5),
                      "second long-press did not reopen the menu")
        // Tap outside (the dimmed area above) dismisses without acting.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88)).tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(app.buttons["React 😂"].firstMatch.exists,
                       "outside tap did not dismiss the menu")
        shot(app, "menu-05-dismissed")
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}

// Disposable localhost fixture: no messages are sent and no payment is made.
final class ContributeUITests: XCTestCase {
    func testOfferReopensAndHandsOffToNativeChatAndDonate() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let link = env["CONTRIBUTE_LINK"], let thread = env["CONTRIBUTE_THREAD"] else {
            throw XCTSkip("Set TEST_RUNNER_CONTRIBUTE_LINK and TEST_RUNNER_CONTRIBUTE_THREAD for an isolated fixture.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["LCHAT_DEV_JOIN"] = link
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        app.activate()
        let space = app.staticTexts["Unnamed space"].firstMatch // an unnamed dev server
        if space.waitForExistence(timeout: 15) { space.tap() }
        let row = app.staticTexts["Contribute"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25), app.debugDescription)
        row.tap()
        let offer = app.webViews.buttons["Offer to help"].firstMatch
        XCTAssertTrue(offer.waitForExistence(timeout: 25), app.debugDescription)
        let other = app.webViews.switches["Other"].firstMatch
        XCTAssertTrue(other.exists, app.debugDescription)
        other.tap()
        let details = app.webViews.textViews.firstMatch
        details.tap(); details.typeText("I can help with grocery shopping")
        app.swipeUp()
        offer.tap()
        let support = app.webViews.buttons["Open support group"].firstMatch
        XCTAssertTrue(support.waitForExistence(timeout: 15), app.debugDescription)
        support.tap()
        XCTAssertTrue(app.staticTexts["Support volunteers"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)

        // Cold open uses the native private key to reload the saved offer.
        app.terminate()
        app.launchEnvironment["LCHAT_TEST_TAP_THREAD"] = thread
        app.launchEnvironment["LCHAT_TEST_TAP_DELAY"] = "2.0"
        app.launch()
        let update = app.webViews.buttons["Update my offer"].firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(app.webViews.textViews.firstMatch.value as? String == "I can help with grocery shopping")
        app.swipeUp()
        let donate = app.webViews.buttons["Donate money"].firstMatch
        XCTAssertTrue(donate.exists)
        donate.tap()
        XCTAssertTrue(app.navigationBars["Donate"].waitForExistence(timeout: 15), app.debugDescription)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Contribute-Donate-native-handoff"; shot.lifetime = .keepAlways; add(shot)
    }
}
