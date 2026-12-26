import XCTest

// 🤖 A tapped banner to an admin, in the real app against two real spaces that
// share a name. Run through `./tools/dev test adminbanner`, which starts them
// (tools/admin-banner-spaces.mjs); without them this skips. No script can press
// a banner, so the push goes in by the app's own door for that (PushManager).
@MainActor final class AdminBannerUITests: XCTestCase {
    private struct Links: Decodable { let links: [String] }
    private let app = XCUIApplication()
    /// A space's row. Its name is learned when it's first opened.
    private static let aSpace = NSPredicate(format: "label IN {'Choir', 'Unnamed space'}")

    func testATappedBannerOpensTheRightAdmin() async throws {
        continueAfterFailure = false
        try XCTSkipIf(spaces.isEmpty, "Run ./tools/dev test adminbanner.")

        // Join both. The first is the one left open, and Admin has never been.
        let links = try JSONDecoder().decode(Links.self, from: await get("/links")).links
        app.launchEnvironment["LCHAT_DEV_JOIN"] = links.joined(separator: " ")
        app.launch()
        let rows = app.staticTexts.matching(Self.aSpace)
        let both = expectation(for: NSPredicate(format: "count >= 2"), evaluatedWith: rows)
        await fulfillment(of: [both], timeout: 40)
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["Altos"].waitForExistence(timeout: 20), "the first space never opened")

        // From closed, about the other one. Twice: its note is there once.
        let (notes, words) = try await banner("notes", from: 1)
        relaunch(tapping: notes)
        let once = sees(words)
        leaves(to: "Tenors")
        relaunch(tapping: notes)
        XCTAssertEqual(sees(words), once, "the note is there again")
        leaves(to: "Tenors")

        // Anything else is on a page of Admin.
        let (report, _) = try await banner("report", from: 0)
        relaunch(tapping: report)
        seesPage("Reports")
        leaves(to: "Altos")
        relaunch(tapping: nil, coming: notes)
        openAdmin()
        app.buttons["Settings"].firstMatch.tap()
        seesPage("Admin")

        // Coming back to one of its pages by tapping "What's new".
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        sees(words)
        leaves(to: "Tenors")
    }

    private func relaunch(tapping push: String?, coming: String? = nil) {
        app.terminate()
        app.launchEnvironment["LCHAT_TEST_TAP_BANNER"] = push
        app.launchEnvironment["LCHAT_TEST_RESUME_BANNER"] = coming
        app.launch()
    }

    @discardableResult private func sees(_ words: String, line: UInt = #line) -> Int {
        let note = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words))
        let there = note.firstMatch.waitForExistence(timeout: 25)
        picture()
        XCTAssertTrue(there, "never saw the note “\(words)”", line: line)
        XCTAssertFalse(app.webViews.firstMatch.exists, "on a web page", line: line)
        return note.count
    }

    private func seesPage(_ title: String, line: UInt = #line) {
        let there = app.navigationBars[title].waitForExistence(timeout: 25)
        picture()
        XCTAssertTrue(there, "not on “\(title)”", line: line)
        XCTAssertFalse(app.webViews.firstMatch.exists, "Admin is native", line: line)
    }

    private func openAdmin() {
        let row = app.staticTexts["Admin"].firstMatch
        if !row.waitForExistence(timeout: 10) { app.staticTexts.matching(Self.aSpace).firstMatch.tap() }
        XCTAssertTrue(row.waitForExistence(timeout: 20), "no Admin in the list")
        row.tap()
    }

    private func leaves(to chat: String, line: UInt = #line) {
        // A page of Admin has its first page behind it.
        for _ in 0..<3 where !app.staticTexts[chat].exists {
            app.navigationBars.buttons.firstMatch.tap()
            if app.staticTexts[chat].waitForExistence(timeout: 5) { break }
        }
        XCTAssertTrue(app.staticTexts[chat].waitForExistence(timeout: 15), "not the space with “\(chat)” in it", line: line)
    }

    private var spaces: String { ProcessInfo.processInfo.environment["BANNER_SPACES"] ?? "" }

    private func get(_ path: String) async throws -> Data {
        try await URLSession.shared.data(from: URL(string: spaces + path)!).0
    }

    private func banner(_ kind: String, from space: Int) async throws -> (push: String, words: String) {
        let got = try JSONSerialization.jsonObject(with: await get("/banner?kind=\(kind)&space=\(space)")) as! [String: Any]
        return (String(decoding: try JSONSerialization.data(withJSONObject: got["push"]!), as: UTF8.self), got["words"] as! String)
    }

    private func picture() {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
