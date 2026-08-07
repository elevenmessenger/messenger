import XCTest
@testable import LChatCore

// 🤖 Where the Mac feed's bottom pin jolts when a verify round finds the scroll
// offset stranded (NativeFeedView.pinUntilSettled). This used to target the
// FIRST loaded message, which on a long chat threw the viewport to the top of
// history and back several times a second — the pin and its own jolt fighting,
// because the jolt culled the last row and the per-row probe's .onDisappear
// deleted the very frame the next verify round reads.
final class FeedJoltAnchorTests: XCTestCase {
  typealias Message = ChatFeedModel.Message

  private func list(_ n: Int) -> [Message] {
    (1...n).map { id in
      Message(id: Int64(id), name: "Alice", text: "m\(id)", mine: false,
              at: 1_700_000_000 + Int64(id), action: false, edited: false)
    }
  }

  func testJoltStaysNearTheBottomOfALongChat() {
    let msgs = list(2_000)
    let jolt = ChatFeedModel.joltAnchor(in: msgs)
    // A few rows back from the newest — NOT message 1. The regression this
    // pins: a long chat must never jolt to the top of loaded history.
    XCTAssertEqual(jolt?.id, 1_996)
    XCTAssertNotEqual(jolt?.id, msgs.first?.id)
  }

  func testJoltLeavesTheNewestRowUndisturbed() throws {
    let msgs = list(500)
    // The last row must stay BELOW the jolt target so it keeps its measured
    // frame — lastRowFlush() reads exactly that frame next round, and a
    // missing one reads as "not flush" and jolts again.
    let jolt = try XCTUnwrap(ChatFeedModel.joltAnchor(in: msgs))
    let last = try XCTUnwrap(msgs.last)
    XCTAssertLessThan(jolt.id, last.id)
  }

  func testShortChatDegradesToTheFirstMessage() {
    // Nothing further back to aim at, and with content this short the jolt is
    // a trivial movement rather than a viewport-shattering jump.
    XCTAssertEqual(ChatFeedModel.joltAnchor(in: list(3))?.id, 1)
    XCTAssertEqual(ChatFeedModel.joltAnchor(in: list(5))?.id, 1)
    // One past the window: the first row it can hold back from.
    XCTAssertEqual(ChatFeedModel.joltAnchor(in: list(6))?.id, 2)
  }

  func testJoltIsNilOnAnEmptyChat() {
    XCTAssertNil(ChatFeedModel.joltAnchor(in: []))
  }
}
