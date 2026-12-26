import XCTest

// 🤖 A phone whose space has signed the person out (mockup 15), against a real
// space (tools/test-space.mjs): told so in the chat and above the chats, with
// everything still there to read. And not told when it isn't so.
final class SignedOutUITests: FakeHomeTestCase {
    private let line = "This space has signed you out. To come back, ask one of its admins for a new invite."
    private var told: XCUIElement { app.staticTexts[line] }
    private var box: XCUIElement { app.textViews.firstMatch }

    /// In Sam's chat, connected.
    private func open() {
        let sam = String(decoding: otherDevice("space"), as: UTF8.self)
        launch("away.wait", key: Self.key, spaces: "[\(sam)]")
        see("Choir")
        app.staticTexts["Choir"].firstMatch.tap()
        chat("Basses").tap()
        see("I will bring cake")
        XCTAssertTrue(box.waitForExistence(timeout: 10))
    }
    private func chat(_ name: String) -> XCUIElement {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "no chat “\(name)”")
        return row
    }
    private func back() { app.navigationBars.buttons.firstMatch.tap() }

    func testToldInTheChatAndAboveTheChats() throws {
        for l in ["light", "dark", "largest"] {
            look = l
            open()
            box.tap()
            box.typeText("Who has the keys?")
            otherDevice("space/remove")
            otherDevice("space/up") // the connection drops; the next one is refused
            XCTAssertTrue(told.waitForExistence(timeout: 30))
            XCTAssertTrue(box.waitForNonExistence(timeout: 5), "nowhere to type what won't be sent")
            see("I will bring cake")
            see("Ada")
            try picture("space-signed-out-chat")
            back()
            XCTAssertTrue(told.waitForExistence(timeout: 5))
            // Above the chats, and over none of them.
            for name in ["Basses", "Rota"] {
                XCTAssertGreaterThanOrEqual(chat(name).frame.minY, told.frame.maxY, name)
            }
            try picture("space-signed-out-list")
            app.terminate()
        }
    }

    func testBackOnANewInviteTheLineGoes() {
        open()
        otherDevice("space/remove")
        otherDevice("space/up")
        XCTAssertTrue(told.waitForExistence(timeout: 30))
        otherDevice("space/back")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(told.waitForNonExistence(timeout: 30))
        if !app.staticTexts["Choir"].exists { back() }
        chat("Basses").tap()
        see("Welcome back")
        XCTAssertTrue(box.waitForExistence(timeout: 10))
    }

    func testASpaceThatCantBeReachedSaysNothing() {
        open()
        for no in ["down", "blocked"] { // nobody answers; the hosting says 403 by itself
            otherDevice("space/" + no)
            XCTAssertFalse(told.waitForExistence(timeout: 12), no)
            XCTAssertTrue(box.exists)
        }
        otherDevice("space/up")
        XCTAssertFalse(told.waitForExistence(timeout: 8))
        see("I will bring cake")
    }
}
