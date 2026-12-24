import XCTest

// 🤖 The app in a simulator against tools/fake-home.mjs, the way a person meets
// it: what's on screen, pressing it, Apple's own accessibility audit, and a
// picture. Run through `./tools/dev test locked`, which starts the fake home;
// without it these skip.
class FakeHomeTestCase: XCTestCase {
    var app: XCUIApplication!
    /// "light", "dark" or "largest" (text).
    var look = "light"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipIf(home.isEmpty, "Run ./tools/dev test locked.")
    }

    private var home: String { ProcessInfo.processInfo.environment["FAKE_HOME"] ?? "" }

    static let key = String(repeating: "A", count: 43) // opens the made-up accounts' lists

    private static let bookClub = #"[{"origin":"https://space.invalid","deviceToken":"t","screenName":"Sam","userPub":"","userPriv":"","myUserId":"u1","groupName":"Book club"}]"#

    /// `key`: an account this phone can open, rather than a locked one.
    /// `passkey`: signed out, with a made-up passkey that signs in to `token`
    /// but whose answer doesn't open the list. `fix`: signed in, with a space, and
    /// what the saved key derives when "Fix this" asks for it ("" = it can't).
    /// `spaces`: the ones on this phone, as JSON of [SavedInstance].
    func launch(_ token: String, key: String? = nil, passkey: String? = nil, fix: String? = nil, spaces: String? = nil) {
        app = XCUIApplication()
        app.launchEnvironment["LCHAT_TEST_HOME_KEY"] = key
        app.launchEnvironment["LCHAT_TEST_SPACES"] = spaces ?? (fix == nil ? nil : Self.bookClub)
        app.launchEnvironment["LCHAT_HOME_BASE"] = home
        if let passkey {
            app.launchEnvironment["LCHAT_TEST_PASSKEY"] = "\(token)/\(passkey)/" + String(repeating: "A", count: 43)
        } else {
            if let fix {
                app.launchEnvironment["LCHAT_TEST_PASSKEY"] = "\(token)/fix/\(fix)"
            }
            app.launchEnvironment["LCHAT_TEST_HOME_TOKEN"] = token
        }
        if look == "largest" {
            app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        // Not XCUIDevice.appearance: setting it never comes back on a busy Mac.
        if look == "dark" { app.launchEnvironment["LCHAT_TEST_DARK"] = "1" }
        app.launch()
    }

    func see(_ text: String, _ timeout: TimeInterval = 15, line: UInt = #line) {
        let found = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "never saw “\(text)”", line: line)
    }
    func button(_ label: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch }

    /// Every screen: only these things to press, each at least 44 points tall,
    /// nothing cut off, and a picture. `behind`: what's under a sheet.
    func check(_ name: String, buttons: [String], behind: [String] = [], line: UInt = #line) throws {
        for label in buttons {
            let b = button(label)
            XCTAssertTrue(b.waitForExistence(timeout: 10), "\(name): no “\(label)”", line: line)
            // The bar's own Close draws smaller than it takes taps, as every sheet's does.
            if b.isHittable, !["Close", "Later"].contains(label) { XCTAssertGreaterThanOrEqual(b.frame.height, 43.9, "\(name): “\(label)”", line: line) }
        }
        // Not this screen's: the keyboard's own keys, and what's behind the sheet.
        var others = app.keyboards.buttons.allElementsBoundByIndex.map(\.label) + ["Dictate", "Passwords"]
        if app.navigationBars["Other ways in"].exists {
            others += ["Unlock from another device", "Use your sign-in phrase", "Use your phrase or another way", "I’ve lost my phrase"].filter { !buttons.contains($0) }
        }
        others += behind.filter { !buttons.contains($0) }
        let have = app.buttons.allElementsBoundByIndex.map(\.label).filter { !others.contains($0) }
        XCTAssertEqual(have.count, buttons.count, "\(name): \(have)", line: line)
        try picture(name)
        try audit(name)
    }

    /// Apple's own accessibility checks.
    func audit(_ name: String, for checks: XCUIAccessibilityAuditType = [.textClipped, .sufficientElementDescription, .trait, .elementDetection]) throws {
        try app.performAccessibilityAudit(for: checks) { issue in
            print("AUDIT \(name) \(self.look): \(issue.compactDescription) \(issue.element?.label ?? "") \(issue.detailedDescription) \(issue.element?.frame ?? .zero)")
            // A one-line field scrolls what doesn't fit; the audit calls that clipped.
            return issue.auditType == .textClipped && [.textField, .secureTextField].contains(issue.element?.elementType)
        }
    }

    func picture(_ name: String) throws {
        Thread.sleep(forTimeInterval: 0.4) // the button's fade, the sheet's slide
        let png = XCUIScreen.main.screenshot().pngRepresentation
        if let dir = ProcessInfo.processInfo.environment["SHOTS"] {
            try png.write(to: URL(fileURLWithPath: dir).appending(path: "ios-\(name)-\(look).png"))
        }
    }

    /// Play the other device (fake-home.mjs, /test/…).
    @discardableResult
    func otherDevice(_ does: String, line: UInt = #line) -> Data {
        var answer = Data()
        let done = expectation(description: does)
        var request = URLRequest(url: URL(string: home + "/test/" + does)!)
        request.httpMethod = "POST"
        URLSession.shared.dataTask(with: request) { data, reply, _ in
            answer = data ?? answer
            XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, 200, does, line: line)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 20)
        return answer
    }
}
