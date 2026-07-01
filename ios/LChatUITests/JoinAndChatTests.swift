import XCTest

// End-to-end drive of the real app against a live server: join via a member
// invite link, land in the DM, send a message, and see the other member's live
// reply arrive over the socket. The server URL/invite ride in via env
// (TEST_RUNNER_INVITE_LINK etc. on the xcodebuild invocation); a scripted peer
// ("Paula") must be listening server-side to produce the reply.
final class JoinAndChatTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testJoinThreadListSendReceive() throws {
        let env = ProcessInfo.processInfo.environment
        guard let invite = env["INVITE_LINK"], !invite.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_INVITE_LINK to a /join/… link for a live server.")
        }
        let outgoing = env["SEND_TEXT"] ?? "hello from Eleven on iOS"
        let expectedReply = env["EXPECT_REPLY"] ?? "hello back from Paula"

        let app = XCUIApplication()
        app.launch()

        // Fresh install → empty state → "Add workspace"
        let add = app.buttons["Add workspace"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10), "no Add workspace button")
        shoot(app, "01-empty-state")
        add.tap()

        // Paste the invite link, continue into the one-shot join webview.
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no invite link field")
        field.tap()
        field.typeText(invite)
        app.buttons["Continue"].firstMatch.tap()

        // The web join form: screen name is prefilled from the invite label.
        let join = webElement(app, "Join the chat")
        XCTAssertTrue(join.waitForExistence(timeout: 20), "web join form never appeared")
        shoot(app, "02-join-form")
        join.tap()

        // Back in native: the thread list shows the DM with the inviter.
        let paula = app.staticTexts["Paula"].firstMatch
        XCTAssertTrue(paula.waitForExistence(timeout: 25), "DM with Paula not in thread list")
        shoot(app, "03-thread-list")
        paula.tap()

        // The feed opens; type into the native composer and send.
        let composer = app.textViews.firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 15), "no composer")
        composer.tap()
        composer.typeText(outgoing)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "no send button")
        send.tap()

        // Our message renders in the webview feed…
        let mine = webElement(app, outgoing)
        XCTAssertTrue(mine.waitForExistence(timeout: 20), "sent message never rendered")
        shoot(app, "04-message-sent")

        // …and Paula's scripted reply arrives live over the socket.
        let reply = webElement(app, expectedReply)
        XCTAssertTrue(reply.waitForExistence(timeout: 60), "Paula's reply never rendered")
        shoot(app, "05-reply-received")
    }

    // Web content exposes elements inconsistently (button vs link vs static text
    // depending on markup) — match any descendant by label.
    private func webElement(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.webViews.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", label)
        ).firstMatch
    }

    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
