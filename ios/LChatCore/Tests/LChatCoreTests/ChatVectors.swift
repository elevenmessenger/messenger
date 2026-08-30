import Foundation
import XCTest
@testable import LChatCore

// 🤖 The shared chat event vectors (test/event-vectors/chat.json), read from
// the SOURCE TREE — the same file the web suite (test/event-vectors.test.mjs)
// runs, so there is no copied fixture to drift (the AppDefaultCommandTests
// pattern). Strict by design: a vector or key the contract names must exist,
// so a test asking for it FAILS rather than skipping when the JSON lags.
enum ChatVectors {
  static var url: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()                // Tests/LChatCoreTests
      .deletingLastPathComponent()                // Tests
      .deletingLastPathComponent()                // LChatCore
      .deletingLastPathComponent()                // ios
      .deletingLastPathComponent()                // repo
      .appending(path: "test/event-vectors/chat.json")
  }

  /// Every entry under "vectors".
  static func all() throws -> [[String: Any]] {
    let data = try Data(contentsOf: url)
    let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any],
                             "chat.json is not a JSON object")
    return try XCTUnwrap(root["vectors"] as? [[String: Any]], "chat.json has no vectors array")
  }

  /// One named vector — a hard failure when it's missing.
  static func vector(_ name: String) throws -> [String: Any] {
    try XCTUnwrap(try all().first { $0["name"] as? String == name },
                  "chat.json has no vector named \(name)")
  }

  /// A vector's decrypted_payload decoded the way the app decodes a blob
  /// (JSONDecoder → MessagePayload).
  static func payload(_ v: [String: Any]) throws -> MessagePayload {
    let obj = try XCTUnwrap(v["decrypted_payload"], "vector has no decrypted_payload")
    let data = try JSONSerialization.data(withJSONObject: obj)
    return try JSONDecoder().decode(MessagePayload.self, from: data)
  }

  /// The server-side frame metadata — id + created_at (seconds).
  static func serverMessage(_ v: [String: Any]) throws -> (id: Int64, at: Int64) {
    let meta = try XCTUnwrap(v["server_message"] as? [String: Any], "vector has no server_message")
    let id = try XCTUnwrap((meta["id"] as? NSNumber)?.int64Value, "server_message.id")
    let at = try XCTUnwrap((meta["created_at"] as? NSNumber)?.int64Value, "server_message.created_at")
    return (id, at)
  }

  /// A vector folded into the feed's Message the way ChatFeedModel.fold does
  /// (reply = payload.replyTo; raw = the payload). `mine` is false — the
  /// vectors are everyone else's messages.
  static func message(_ v: [String: Any]) throws -> ChatFeedModel.Message {
    let p = try payload(v)
    let meta = try serverMessage(v)
    return ChatFeedModel.Message(id: meta.id, name: p.name ?? "", text: p.text ?? "",
                                 mine: false, at: meta.at, action: p.action ?? false,
                                 edited: false, attachments: p.attachments ?? [],
                                 reply: p.replyTo, raw: p)
  }
}
