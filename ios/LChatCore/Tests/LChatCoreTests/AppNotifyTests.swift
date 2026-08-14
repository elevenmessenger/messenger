import XCTest
@testable import LChatCore

// 🤖 The native half of the notification contract (web twin: the
// "eventNotifies" test in test/apps.test.mjs). A mini-app's events are silent
// by default; a notice or the app's own `notifies` declaration opts one in.
final class AppNotifyTests: XCTestCase {

    // Not a mini-app event: never ours to silence.
    func testChatMessagesAlwaysNotify() {
        XCTAssertTrue(AppNotify.merits(event: ["text": "hello"]))
        XCTAssertTrue(AppNotify.merits(event: ["type": "chat", "text": "hello"]))
        XCTAssertTrue(AppNotify.merits(event: ["type": "reaction", "emoji": "👍"]))
        XCTAssertTrue(AppNotify.merits(event: [:]))
        // Unnamespaced types belong to no app — left alone.
        XCTAssertTrue(AppNotify.merits(event: ["type": "somethingelse"]))
    }

    // The default: state traffic never buzzes.
    func testUndeclaredAppEventsAreSilent() {
        XCTAssertFalse(AppNotify.merits(event: ["type": "board.stroke", "points": [1, 2]]))
        XCTAssertFalse(AppNotify.merits(event: ["type": "todo.done", "id": "1"]))
        XCTAssertFalse(AppNotify.merits(event: ["type": "todo.move", "id": "1"]))
        // An app with no bundled schema declares nothing.
        XCTAssertFalse(AppNotify.merits(event: ["type": "myhabits.checkin"]))
    }

    // Way one: the event carries its own words (a fired reminder).
    func testNoticeSpeaksWithoutADeclaration() {
        XCTAssertTrue(AppNotify.merits(event: [
            "type": "remind.fire",
            "notice": ["title": "⏰ Reminder", "body": "Call mum"],
        ]))
        // A notice with no title says nothing, so it doesn't count.
        XCTAssertFalse(AppNotify.merits(event: [
            "type": "remind.fire", "notice": ["body": "no title"],
        ]))
    }

    // Way two: the app's schema declares the type — the same list the web
    // reads from web/static/apps/schemas/todo.json.
    func testSchemaDeclarationOptsAnEventIn() {
        XCTAssertTrue(AppNotify.merits(event: ["type": "todo.add", "text": "buy milk"]))
        XCTAssertEqual(AppNotify.declaredTypes("todo"), ["todo.add"])
        XCTAssertEqual(AppNotify.declaredTypes("remind"), [])
        XCTAssertEqual(AppNotify.declaredTypes("nosuchapp"), [])
    }

    // The notice is what an app native has no projection for says — a poll,
    // a member-built app. Both halves ride in the banner body; the title slot
    // belongs to the chat, as it does for every other notification.
    func testNoticeCarriesTheWords() {
        let v = AppNotify.inspect(event: [
            "type": "poll.create",
            "q": "Lunch?",
            "notice": ["title": "📊 New poll", "body": "Lunch?"],
        ])
        XCTAssertTrue(v.merits)
        XCTAssertEqual(v.notice, AppNotify.Notice(title: "📊 New poll", body: "Lunch?"))
        XCTAssertEqual(v.notice.map(AppNotify.line), "📊 New poll — Lunch?")

        // A title on its own stands alone (no dangling dash).
        let bare = AppNotify.inspect(event: ["type": "x.y", "notice": ["title": "Board cleared"]])
        XCTAssertEqual(bare.notice.map(AppNotify.line), "Board cleared")

        // Silent events bring no words, and a chat message isn't ours to word.
        XCTAssertNil(AppNotify.inspect(event: ["type": "board.stroke"]).notice)
        XCTAssertNil(AppNotify.inspect(event: ["text": "hello"]).notice)
    }
}
