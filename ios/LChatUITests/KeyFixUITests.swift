import XCTest

// 🤖 "Fix this" in Ways to unlock on the iPhone (mockup 13): a saved key that
// only signs you in, on a phone whose spaces are open. The key is made up
// (HomeAuth.testAnswer), so Apple's own sheet isn't part of this.
final class KeyFixUITests: FakeHomeTestCase {
    private let key = String(repeating: "A", count: 43)

    /// The list, from the account menu.
    private func waysToUnlock(_ token: String = "signs.wait", derives: String? = nil) {
        otherDevice("end") // what an earlier test saved
        launch(token, key: key, fix: derives ?? key)
        XCTAssertTrue(app.buttons["Account"].waitForExistence(timeout: 20))
        for _ in 0..<50 where !app.buttons["Account"].isHittable { usleep(100_000) } // a first launch is still laying out
        app.buttons["Account"].tap()
        XCTAssertTrue(app.buttons["Ways to unlock"].waitForExistence(timeout: 10))
        app.buttons["Ways to unlock"].tap()
        see("Ways to unlock")
        reach(fix)
        XCTAssertTrue(fix.waitForExistence(timeout: 15))
    }
    // Not elementDetection: it reads the list showing above a half-height sheet,
    // which VoiceOver rightly leaves alone while the sheet is up. Not textClipped:
    // in a sheet over a sheet it says every text "may be" clipped if the size
    // changes, even the ones that fit at the largest. `growth` measures it.
    private let checks: XCUIAccessibilityAuditType = [.sufficientElementDescription, .trait]
    /// How tall each text on the step is, by size.
    private var growth: [String: [CGFloat]] = [:]
    private var fix: XCUIElement { button("Fix this: 1Password") }

    /// The largest text doesn't fit the screen, and a list only has what's near it.
    private func reach(_ e: XCUIElement) {
        guard look == "largest" else { return }
        for _ in 0..<8 where !(e.exists && e.isHittable) { app.swipeUp(velocity: .slow) }
    }
    private func words(_ s: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    func testEveryStateInLightDarkAndTheLargestText() throws {
        continueAfterFailure = true
        for l in ["light", "dark", "largest"] {
            look = l
            waysToUnlock()
            see("Signs you in, but can't unlock")
            XCTAssertGreaterThanOrEqual(fix.frame.height, 43.9)
            try picture("ways-fix")
            fix.tap()
            see("Let this key open your spaces")
            try picture("keyfix")
            reach(button("Use this key"))
            for b in ["Use this key", "Not now"] { XCTAssertGreaterThanOrEqual(button(b).frame.height, 43.9, b) }
            try audit("keyfix", for: checks)
            for text in ["Let this key open your spaces", "Use it once now and it’ll be able to."] {
                growth[text, default: []].append(words(text).frame.height)
            }
            button("Use this key").tap()
            _ = button("Use this key").waitForNonExistence(timeout: 15)
            reach(words("Done. This key can"))
            see("Done. This key can open your spaces now.")
            see("Opens your spaces")
            XCTAssertFalse(fix.exists)
            try picture("ways-fixed")
            try audit("ways-fixed", for: checks)
        }
        XCTAssertEqual(growth.count, 2)
        for (text, tall) in growth { XCTAssertGreaterThan(tall[2], tall[0] * 4, "\(text) wraps, whole, at the largest size") }
    }

    func testASaveThatFailedIsTriedAgainWithoutTheKey() throws {
        waysToUnlock("signs.nosave")
        fix.tap()
        XCTAssertTrue(button("Use this key").waitForExistence(timeout: 10))
        button("Use this key").tap()
        see("That didn’t save, so nothing has changed.")
        try picture("keyfix-failed")
        try audit("keyfix-failed", for: checks)
        button("Try again").tap()
        see("Done. This key can open your spaces now.")
    }

    func testAKeyThatCantUnlockLeadsToThePhrase() throws {
        waysToUnlock(derives: "")
        fix.tap()
        XCTAssertTrue(button("Use this key").waitForExistence(timeout: 10))
        button("Use this key").tap()
        see("Make a phrase to do that.")
        try picture("keyfix-cant")
        button("Make a phrase").tap()
        see("Confirm it’s you")
    }

    func testNotNowChangesNothing() {
        waysToUnlock()
        fix.tap()
        XCTAssertTrue(button("Not now").waitForExistence(timeout: 10))
        button("Not now").tap()
        XCTAssertTrue(button("Use this key").waitForNonExistence(timeout: 10))
        XCTAssertTrue(fix.isHittable)
    }
}
