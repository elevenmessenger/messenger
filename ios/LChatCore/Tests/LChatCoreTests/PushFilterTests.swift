import XCTest
@testable import LChatCore

final class PushFilterTests: XCTestCase {
    private func payload(_ json: String) throws -> MessagePayload {
        try JSONDecoder().decode(MessagePayload.self, from: Data(json.utf8))
    }

    private func notifies(_ json: String, threadMuted: Bool = false,
                          mutedPeople: Set<String> = [], myUid: String? = "me") throws -> Bool {
        PushFilter.shouldNotify(try payload(json), threadMuted: threadMuted,
                                mutedPeople: mutedPeople, myUid: myUid)
    }

    private let message = #"{"uid":"ann","name":"Ann","text":"hi"}"#
    private let reactionToMe = #"{"type":"reaction","uid":"ann","targetUid":"me","emoji":"👍","on":true}"#

    func testOrdinaryMessageNotifies() throws {
        XCTAssertTrue(try notifies(message))
        XCTAssertTrue(try notifies(#"{"text":"legacy, no uid"}"#, mutedPeople: ["ann"]))
        XCTAssertTrue(try notifies(message, mutedPeople: ["bob"]))
    }

    func testMutedThreadAndMutedPersonAreDropped() throws {
        XCTAssertFalse(try notifies(message, threadMuted: true))
        XCTAssertFalse(try notifies(message, mutedPeople: ["ann"]))
        XCTAssertFalse(try notifies(reactionToMe, threadMuted: true))
        XCTAssertFalse(try notifies(reactionToMe, mutedPeople: ["ann"]))
    }

    func testReactionNotifiesOnlyTheAuthor() throws {
        XCTAssertTrue(try notifies(reactionToMe))
        XCTAssertFalse(try notifies(reactionToMe, myUid: "bob"))
        XCTAssertFalse(try notifies(reactionToMe, myUid: nil))
    }

    func testUnreactAndLegacyReactionAreDropped() throws {
        XCTAssertFalse(try notifies(#"{"type":"reaction","uid":"ann","targetUid":"me","emoji":"👍","on":false}"#))
        // No targetUid must not match an entry with no myUid (nil == nil).
        XCTAssertFalse(try notifies(#"{"type":"reaction","uid":"ann","emoji":"👍","on":true}"#, myUid: nil))
    }

    func testThreadConvertIsDropped() throws {
        XCTAssertFalse(try notifies(#"{"type":"threadconvert","uid":"ann","root":1,"ids":[2,3]}"#))
    }
}
