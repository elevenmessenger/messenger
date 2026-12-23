import XCTest

// 🤖 The locked screens as a person meets them (mockup 11), in the simulator
// against tools/fake-home.mjs: real taps, Apple's own accessibility audit on
// every screen, and a picture of each. Run through `./tools/dev test locked`,
// which starts the fake home; without it these skip.
final class LockedScreenUITests: XCTestCase {
    private var app: XCUIApplication!
    /// "light", "dark" or "largest" (text).
    private var look = "light"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(home.isEmpty, "Run ./tools/dev test locked.")
    }

    private var home: String { ProcessInfo.processInfo.environment["FAKE_HOME"] ?? "" }

    private func launch(_ token: String) {
        app = XCUIApplication()
        app.launchEnvironment["LCHAT_HOME_BASE"] = home
        app.launchEnvironment["LCHAT_TEST_HOME_TOKEN"] = token
        if look == "largest" {
            app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        // Not XCUIDevice.appearance: setting it never comes back on a busy Mac.
        if look == "dark" { app.launchEnvironment["LCHAT_TEST_DARK"] = "1" }
        app.launch()
    }

    private func see(_ text: String, _ timeout: TimeInterval = 15, line: UInt = #line) {
        let found = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "never saw “\(text)”", line: line)
    }
    private func button(_ label: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch }

    /// Every screen: only these things to press, each at least 44 points tall,
    /// nothing cut off, and a picture.
    private func check(_ name: String, buttons: [String], line: UInt = #line) throws {
        for label in buttons {
            let b = button(label)
            XCTAssertTrue(b.waitForExistence(timeout: 10), "\(name): no “\(label)”", line: line)
            // The bar's own Close draws smaller than it takes taps, as every sheet's does.
            if b.isHittable, label != "Close" { XCTAssertGreaterThanOrEqual(b.frame.height, 43.9, "\(name): “\(label)”", line: line) }
        }
        // Not this screen's: the keyboard's own keys, and what's behind the sheet.
        var others = app.keyboards.buttons.allElementsBoundByIndex.map(\.label) + ["Dictate", "Passwords"]
        if app.navigationBars["Other ways in"].exists {
            others += ["Unlock from another device", "Use your sign-in phrase", "Use your phrase or another way", "I’ve lost my phrase"].filter { !buttons.contains($0) }
        }
        let have = app.buttons.allElementsBoundByIndex.map(\.label).filter { !others.contains($0) }
        XCTAssertEqual(have.count, buttons.count, "\(name): \(have)", line: line)
        Thread.sleep(forTimeInterval: 0.4) // the button's fade, the sheet's slide
        let png = XCUIScreen.main.screenshot().pngRepresentation
        if let dir = ProcessInfo.processInfo.environment["SHOTS"] {
            try png.write(to: URL(fileURLWithPath: dir).appending(path: "ios-\(name)-\(look).png"))
        }
        try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription, .trait, .elementDetection]) { issue in
            print("AUDIT \(name) \(self.look): \(issue.compactDescription) \(issue.element?.label ?? "")")
            // A one-line field scrolls what doesn't fit; the audit calls that clipped.
            return issue.auditType == .textClipped && [.textField, .secureTextField].contains(issue.element?.elementType)
        }
    }

    private func everyScreen() throws {
        launch("both.wait")
        see("Your spaces are locked on this iPhone.")
        try check("locked-both", buttons: ["Unlock from another device", "Use your phrase or another way"])
        button("Use your phrase or another way").tap()
        see("Other ways in")
        try check("sheet-both", buttons: ["Close", "Use your sign-in phrase", "Ask someone to re-invite you", "Add from a link",
                                          "Start fresh", "Use a different account", "Copy code"])
        button("Use your sign-in phrase").tap()
        see("Sign in with your phrase")
        try check("phrase", buttons: ["Show", "Unlock", "Cancel"])
        button("Cancel").tap()
        button("Unlock from another device").tap()
        see("Open Eleven on your other device")
        try check("waiting", buttons: ["Use your phrase or another way"])

        launch("key.wait")
        try check("locked-key", buttons: ["Unlock with your passkey", "Other ways to unlock"])
        launch("device.no")
        try check("locked-device", buttons: ["Unlock from another device", "I don’t have another device"])
        button("Unlock from another device").tap()
        see("Your other device said no.")
        try check("said-no", buttons: ["Ask again", "I don’t have another device"])
        launch("phrase.wait")
        try check("locked-phrase", buttons: ["Use your sign-in phrase", "I’ve lost my phrase"])
        button("I’ve lost my phrase").tap()
        see("Your spaces are locked with your phrase.")
        try check("sheet-phrase", buttons: ["Close", "Ask someone to re-invite you", "Add from a link",
                                            "Start fresh", "Use a different account", "Copy code"])

        launch("both.codes")
        button("Unlock from another device").tap()
        see("Same code on both?")
        try check("codes", buttons: ["They match", "They don't match"])
        button("They match").tap()
        see("Now tap Allow on your other device")
        try check("allow", buttons: ["Use your phrase or another way"])

        launch("both.offline")
        see("You may be offline.")
        try check("offline", buttons: ["Try again"])
        launch("both.ended")
        see("signed out of Eleven")
        try check("signed-out", buttons: ["Continue with Apple", "Other ways to sign in"])
    }

    func testEveryScreenInLightDarkAndTheLargestText() throws {
        continueAfterFailure = true // one bad screen shouldn't hide the next
        for l in ["light", "dark", "largest"] { look = l; try everyScreen() }
    }

    func testAnotherDeviceOpensTheList() {
        launch("both.allow")
        XCTAssertTrue(button("Unlock from another device").waitForExistence(timeout: 15))
        button("Unlock from another device").tap()
        // Looking in the sheet: the code comes and gets them.
        button("Use your phrase or another way").tap()
        XCTAssertTrue(button("They match").waitForExistence(timeout: 15))
        button("They match").tap()
        see("Welcome to Eleven")
    }

    func testThePhraseOpensTheList() {
        launch("both.wait")
        XCTAssertTrue(button("Use your phrase or another way").waitForExistence(timeout: 15))
        button("Use your phrase or another way").tap()
        button("Use your sign-in phrase").tap()
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("correct-horse-battery-staple-orbit-velvet-lantern\n")
        see("Welcome to Eleven", 25)
    }

    func testAnotherWayTakesTheRequestBack() {
        launch("both.wait")
        XCTAssertTrue(button("Unlock from another device").waitForExistence(timeout: 15))
        button("Unlock from another device").tap()
        see("Open Eleven on your other device")
        button("Use your phrase or another way").tap()
        button("Use your sign-in phrase").tap()
        XCTAssertTrue(button("Cancel").waitForExistence(timeout: 10))
        button("Cancel").tap()
        see("Your spaces are locked on this iPhone.")
        XCTAssertTrue(button("Unlock from another device").exists, "as it was, not Ask again")
    }

    func testADifferentAccountSignsOut() {
        launch("device.wait")
        XCTAssertTrue(button("I don’t have another device").waitForExistence(timeout: 15))
        button("I don’t have another device").tap()
        button("Use a different account").tap()
        see("Secure group chat")
    }
}
