import XCTest
@testable import LChatCore

// Presence wire contract: the "presence" hub frame and the roster's stamped
// presence field decode as the server sends them (presence.go / PR #413), so
// the native dots read the same states the web does.
final class PresenceTests: XCTestCase {
  func testPresenceFrameDecodes() throws {
    let json = #"{"type":"presence","user_id":"u-alice","presence":"away"}"#
    let frame = try JSONDecoder().decode(ChatSocket.Frame.self, from: Data(json.utf8))
    XCTAssertEqual(frame.type, "presence")
    XCTAssertEqual(frame.user_id, "u-alice")
    XCTAssertEqual(frame.presence, "away")
    XCTAssertNil(frame.thread_id) // presence is roster-wide, never thread-scoped
  }

  // Older frames (msg/typing/…) carry no presence fields — they must keep
  // decoding with the new optionals absent.
  func testFramesWithoutPresenceStillDecode() throws {
    let json = #"{"type":"msg","thread_id":"t1","id":7,"created_at":1700000000,"blob":"x"}"#
    let frame = try JSONDecoder().decode(ChatSocket.Frame.self, from: Data(json.utf8))
    XCTAssertEqual(frame.type, "msg")
    XCTAssertNil(frame.user_id)
    XCTAssertNil(frame.presence)
  }

  func testRosterEntryCarriesPresence() throws {
    let json = #"{"user_id":"u1","label":"Alice","public_key":"pk","presence":"online"}"#
    let entry = try JSONDecoder().decode(RosterEntry.self, from: Data(json.utf8))
    XCTAssertEqual(entry.presence, "online")

    // The field is omitempty on the server — absent must decode too.
    let legacy = #"{"user_id":"u2","label":"Bob","public_key":"pk2"}"#
    let bob = try JSONDecoder().decode(RosterEntry.self, from: Data(legacy.utf8))
    XCTAssertNil(bob.presence)
  }
}
