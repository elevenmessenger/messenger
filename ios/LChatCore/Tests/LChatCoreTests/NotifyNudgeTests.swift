import XCTest
@testable import LChatCore

// 🤖 When the "Get a heads-up…" offer shows, and what it says.
final class NotifyNudgeTests: XCTestCase {
    func testOffersOnlyBeforeTheSystemHasAnAnswer() {
        XCTAssertTrue(NotifyNudge.shouldOffer(.notAsked, snoozedUntil: nil))
        XCTAssertFalse(NotifyNudge.shouldOffer(.allowed, snoozedUntil: nil))
        XCTAssertFalse(NotifyNudge.shouldOffer(.denied, snoozedUntil: nil), "a no is Settings' to change")
    }

    func testNotNowSnoozesThenComesBack() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(NotifyNudge.shouldOffer(.notAsked, now: now, snoozedUntil: now.addingTimeInterval(60)))
        XCTAssertTrue(NotifyNudge.shouldOffer(.notAsked, now: now, snoozedUntil: now.addingTimeInterval(-60)))
    }

    func testPromptNamesThePersonInADirectChat() {
        XCTAssertEqual(NotifyNudge.prompt(isDirect: true, otherName: "Priya"), "Get a heads-up when Priya replies?")
        XCTAssertEqual(NotifyNudge.prompt(isDirect: false, otherName: "Book club"), "Get a heads-up when someone replies?")
        XCTAssertEqual(NotifyNudge.prompt(isDirect: true, otherName: "  "), "Get a heads-up when someone replies?")
    }
}
