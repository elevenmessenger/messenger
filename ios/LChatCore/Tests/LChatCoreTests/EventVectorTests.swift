import XCTest
@testable import LChatCore

// Cross-platform event contract tests: ensures MessagePayload deserialization
// and message/reaction/edit/delete handling matches the web (chat.js) side.
// Vectors sourced from test/event-vectors.json.

final class EventVectorTests: XCTestCase {
  // Helper: load the shared vector file
  func loadVectors() -> [String: Any]? {
    guard let path = Bundle(for: type(of: self)).path(forResource: "event-vectors", ofType: "json") else {
      return nil
    }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
      return nil
    }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  func testPlainTextMessage() {
    // Plain text message with no attachments or reply.
    let payload = MessagePayload(
      type: nil,
      uid: "user-alice-1",
      name: "Alice",
      text: "Hello everyone",
      ts: 1700000000000,
      action: nil,
      attachments: nil,
      replyTo: nil
    )

    XCTAssertEqual(payload.name, "Alice", "name should be set")
    XCTAssertEqual(payload.text, "Hello everyone", "text should be set")
    XCTAssertEqual(payload.uid, "user-alice-1", "uid should be set")
    XCTAssertEqual(payload.ts, 1700000000000, "ts should be set (ms)")
    XCTAssertNil(payload.type, "type should be nil (legacy chat message)")
    XCTAssertNil(payload.action, "action should be nil")
    XCTAssertNil(payload.attachments, "attachments should be nil")
    XCTAssertNil(payload.replyTo, "replyTo should be nil")
    XCTAssertTrue(payload.isRenderableChat, "untyped messages are renderable")
  }

  func testMessageWithAttachments() {
    let attachments = [
      Attachment(
        id: "blob-img-1",
        name: "photo.jpg",
        type: "image/jpeg",
        w: 1920,
        h: 1080,
        size: 524288,
        poster: nil,
        dur: nil
      ),
      Attachment(
        id: "blob-file-1",
        name: "report.pdf",
        type: "application/pdf",
        w: nil,
        h: nil,
        size: 2097152,
        poster: nil,
        dur: nil
      ),
    ]

    let payload = MessagePayload(
      type: nil,
      uid: "user-bob-1",
      name: "Bob",
      text: "Check these out",
      ts: 1700000001000,
      action: nil,
      attachments: attachments,
      replyTo: nil
    )

    XCTAssertEqual(payload.attachments?.count, 2, "should have two attachments")
    let img = payload.attachments?[0]
    XCTAssertEqual(img?.id, "blob-img-1", "image id should match")
    XCTAssertEqual(img?.name, "photo.jpg", "image name should match")
    XCTAssertTrue(img?.isImage ?? false, "image type should be detected")
    XCTAssertFalse(img?.isVideo ?? false, "image should not be a video")
    XCTAssertEqual(img?.w, 1920, "image width should be set")

    let file = payload.attachments?[1]
    XCTAssertEqual(file?.type, "application/pdf", "file type should match")
    XCTAssertFalse(file?.isImage ?? false, "file should not be an image")
  }

  func testMessageWithReply() {
    let replyRef = ReplyRef(id: 12345, name: "Alice", snippet: "Hello everyone")
    let payload = MessagePayload(
      type: nil,
      uid: "user-charlie-1",
      name: "Charlie",
      text: "I agree!",
      ts: 1700000002000,
      action: nil,
      attachments: nil,
      replyTo: replyRef
    )

    XCTAssertNotNil(payload.replyTo, "replyTo should be present")
    XCTAssertEqual(payload.replyTo?.id, 12345, "reply id should match")
    XCTAssertEqual(payload.replyTo?.name, "Alice", "reply name should match")
    XCTAssertEqual(payload.replyTo?.snippet, "Hello everyone", "reply snippet should match")
  }

  func testActionLine() {
    // A /me-style action line (e.g., from a to-do app).
    let payload = MessagePayload(
      type: nil,
      uid: "app:todo",
      name: "Todo Bot",
      text: "added 'milk'",
      ts: 1700000003000,
      action: true,
      attachments: nil,
      replyTo: nil
    )

    XCTAssertTrue(payload.action ?? false, "action flag should be set")
    XCTAssertEqual(payload.uid, "app:todo", "app uid should have app: prefix")
  }

  func testMessageWithVideo() {
    let video = Attachment(
      id: "blob-vid-1",
      name: "clip.mp4",
      type: "video/mp4",
      w: 1280,
      h: 720,
      size: 5242880,
      poster: "blob-vid-1-poster",
      dur: 45.5
    )

    let payload = MessagePayload(
      type: nil,
      uid: "user-diana-1",
      name: "Diana",
      text: "Check this video",
      ts: 1700000004000,
      action: nil,
      attachments: [video],
      replyTo: nil
    )

    let att = payload.attachments?[0]
    XCTAssertTrue(att?.isVideo ?? false, "video type should be detected")
    XCTAssertFalse(att?.isImage ?? false, "video should not be an image")
    XCTAssertEqual(att?.dur, 45.5, "video duration should be set")
    XCTAssertEqual(att?.poster, "blob-vid-1-poster", "video poster should be set")
  }

  func testReactionEvent() {
    // Reactions are now encrypted events (type="reaction") that fold into message reactions.
    let reactionAdd = MessagePayload(
      type: "reaction",
      uid: "user-alice-1",
      name: "Alice",
      text: nil,
      ts: 1700000010000,
      action: nil,
      attachments: nil,
      replyTo: nil,
      targetSid: 12345,
      targetUid: "user-eve-1",
      emoji: "👍",
      on: true,
      targetText: "buy milk"
    )

    XCTAssertTrue(reactionAdd.isReactionEvent, "should be identified as a reaction event")
    XCTAssertEqual(reactionAdd.type, "reaction", "type should be 'reaction'")
    XCTAssertEqual(reactionAdd.targetSid, 12345, "targetSid should be the message id")
    XCTAssertEqual(reactionAdd.targetUid, "user-eve-1", "targetUid should be the reacted-to message's author")
    XCTAssertEqual(reactionAdd.emoji, "👍", "emoji should match")
    XCTAssertTrue(reactionAdd.on ?? false, "on should be true for adding")
    XCTAssertEqual(reactionAdd.uid, "user-alice-1", "uid should be the reactor's id")
    XCTAssertEqual(reactionAdd.name, "Alice", "name should be the reactor's name")

    // The push-side contract (sw.js + the NSE): only the reacted-to message's
    // author is shown a reaction notification, decided by comparing targetUid
    // to the local user after decryption.
    XCTAssertEqual(reactionAdd.targetUid, "user-eve-1")
    XCTAssertNotEqual(reactionAdd.targetUid, reactionAdd.uid, "reactor and author differ in this vector")

    // The sidebar-side contract: targetText is a snippet of the reacted-to
    // message, stamped by the reacting client so the chat list can quote it
    // from last_blob alone. The fold ignores it (see expected_fold_event).
    XCTAssertEqual(reactionAdd.targetText, "buy milk", "targetText carries the reacted-to snippet")

    let reactionRemove = MessagePayload(
      type: "reaction",
      uid: "user-bob-1",
      name: "Bob",
      text: nil,
      ts: 1700000015000,
      action: nil,
      attachments: nil,
      replyTo: nil,
      targetSid: 12346,
      targetUid: "user-eve-1",
      emoji: "❤️",
      on: false,
      targetText: "shipped it 🎉"
    )

    XCTAssertTrue(reactionRemove.isReactionEvent, "should be identified as a reaction event")
    XCTAssertFalse(reactionRemove.on ?? true, "on should be false for removing")
    XCTAssertEqual(reactionRemove.targetUid, "user-eve-1", "targetUid rides on removals too")
    XCTAssertEqual(reactionRemove.targetText, "shipped it 🎉", "so does targetText — an un-react still speaks in the sidebar")
  }

  func testReactionFold() {
    // The native fold must match chat.js's "chat.reaction" handler: events
    // accumulate keyed by (emoji, uid), the tally derives from the on=true
    // set, and replaying an event is idempotent (a history re-pull can never
    // double-count).
    var m = ChatFeedModel.Message(id: 12345, name: "Eve", text: "hello",
                                  mine: false, at: 1700000000, edited: false)
    let add = MessagePayload(type: "reaction", uid: "user-alice-1", name: "Alice",
                             ts: 1700000010000, targetSid: 12345,
                             targetUid: "user-eve-1", emoji: "👍", on: true)

    XCTAssertTrue(ChatFeedModel.foldReaction(add, into: &m, me: "user-eve-1"))
    XCTAssertEqual(m.reactions, [Reaction(emoji: "👍", count: 1, mine: false)],
                   "add derives a count of 1, not mine")

    XCTAssertTrue(ChatFeedModel.foldReaction(add, into: &m, me: "user-eve-1"))
    XCTAssertEqual(m.reactions, [Reaction(emoji: "👍", count: 1, mine: false)],
                   "re-folding the same event is a no-op on the tally")

    var mine = add
    mine.uid = "user-eve-1"
    XCTAssertTrue(ChatFeedModel.foldReaction(mine, into: &m, me: "user-eve-1"))
    XCTAssertEqual(m.reactions, [Reaction(emoji: "👍", count: 2, mine: true)],
                   "my own uid among the reactors sets the mine flag")

    var remove = add
    remove.on = false
    XCTAssertTrue(ChatFeedModel.foldReaction(remove, into: &m, me: "user-eve-1"))
    XCTAssertEqual(m.reactions, [Reaction(emoji: "👍", count: 1, mine: true)],
                   "a removal folds that reactor out of the tally")

    var elsewhere = add
    elsewhere.targetSid = 99999
    XCTAssertFalse(ChatFeedModel.foldReaction(elsewhere, into: &m, me: "user-eve-1"),
                   "an event for another message never touches this one")
  }

  func testOptimisticSendLifecycle() {
    // The optimistic-send contract (web parity — chat.js): a message folds as a
    // PENDING copy the instant it's sent, then its own echo (same _cid, now a
    // real server id) UPGRADES that copy in place rather than duplicating it.
    let cid = "cid-abc"
    var list: [ChatFeedModel.Message] = []

    // 1. Optimistic copy: a synthetic pending id (sorts last), pending, keyed by cid.
    var pending = ChatFeedModel.Message(id: (1 << 62), name: "Ada", text: "hi there",
                                        mine: true, at: 1700000000, edited: false)
    pending.cid = cid
    pending.pending = true
    ChatFeedModel.foldOptimistic(pending, pairCid: cid, pending: true, into: &list)
    XCTAssertEqual(list.count, 1, "the pending copy shows immediately")
    XCTAssertTrue(list[0].pending, "flagged pending")
    XCTAssertEqual(list[0].cid, cid, "keyed by the client id")

    // 2. Our own echo confirms it: adopt the server id, drop pending, no duplicate.
    let echo = ChatFeedModel.Message(id: 42, name: "Ada", text: "hi there",
                                     mine: true, at: 1700000005, edited: false)
    ChatFeedModel.foldOptimistic(echo, pairCid: cid, pending: false, into: &list)
    XCTAssertEqual(list.count, 1, "the echo upgrades in place — no duplicate")
    XCTAssertEqual(list[0].id, 42, "adopts the real server id")
    XCTAssertFalse(list[0].pending, "no longer pending")
    XCTAssertNil(list[0].cid, "client id cleared on confirm")
    XCTAssertEqual(list[0].at, 1700000005, "adopts the server time")

    // 3. A duplicate echo (reconnect / history re-pull) is idempotent.
    ChatFeedModel.foldOptimistic(echo, pairCid: cid, pending: false, into: &list)
    XCTAssertEqual(list.count, 1, "re-folding the confirmed message changes nothing")
  }

  func testOptimisticRowKeepsItsViewID() {
    // 🤖 The row identity (viewID) a surface keys on survives the echo and any
    // later replay — chat.js keys rows on the client id for life for the same
    // reason. A changed identity rebuilds the bubble you just sent.
    let cid = "cid-row"
    let pendingID: Int64 = (1 << 62) + 7
    var list: [ChatFeedModel.Message] = []
    var pending = ChatFeedModel.Message(id: pendingID, name: "Ada", text: "hi",
                                        mine: true, at: 1, edited: false)
    pending.cid = cid
    pending.pending = true
    ChatFeedModel.foldOptimistic(pending, pairCid: cid, pending: true, into: &list)
    XCTAssertEqual(list[0].viewID, pendingID, "a pending copy's row is its pending id")

    let echo = ChatFeedModel.Message(id: 42, name: "Ada", text: "hi",
                                     mine: true, at: 2, edited: false)
    ChatFeedModel.foldOptimistic(echo, pairCid: cid, pending: false, into: &list)
    XCTAssertEqual(list[0].id, 42, "server work speaks the real id")
    XCTAssertEqual(list[0].viewID, pendingID, "the row keeps the identity it was shown under")

    // A replay of the same server message (reconnect / re-pull) arrives with
    // no originID of its own — it must not hand the row a new identity.
    ChatFeedModel.foldOptimistic(echo, pairCid: nil, pending: false, into: &list)
    XCTAssertEqual(list[0].viewID, pendingID, "a replay keeps the row")

    // Everything that never went through the optimistic path: viewID == id.
    let other = ChatFeedModel.Message(id: 50, name: "Bo", text: "yo",
                                      mine: false, at: 3, edited: false)
    ChatFeedModel.foldOptimistic(other, pairCid: nil, pending: false, into: &list)
    XCTAssertEqual(list.last?.viewID, 50)
  }

  func testOptimisticPendingSortsLast() {
    // A pending copy sits below every confirmed message until its echo slots it
    // into server order (mirrors the web bySidPendingLast comparator).
    var list: [ChatFeedModel.Message] = []
    let first = ChatFeedModel.Message(id: 100, name: "Bo", text: "first",
                                      mine: false, at: 10, edited: false)
    ChatFeedModel.foldOptimistic(first, pairCid: nil, pending: false, into: &list)
    var mine = ChatFeedModel.Message(id: (1 << 62), name: "Ada", text: "mine",
                                     mine: true, at: 20, edited: false)
    mine.cid = "z"; mine.pending = true
    ChatFeedModel.foldOptimistic(mine, pairCid: "z", pending: true, into: &list)
    XCTAssertEqual(list.map { $0.text }, ["first", "mine"], "pending sits at the bottom")

    // A higher-id message arriving before our echo still lands before the pending copy.
    let later = ChatFeedModel.Message(id: 200, name: "Cy", text: "later",
                                      mine: false, at: 30, edited: false)
    ChatFeedModel.foldOptimistic(later, pairCid: nil, pending: false, into: &list)
    XCTAssertEqual(list.map { $0.text }, ["first", "later", "mine"], "pending stays last until confirmed")

    // On confirm it slots into server order.
    let confirm = ChatFeedModel.Message(id: 150, name: "Ada", text: "mine",
                                        mine: true, at: 20, edited: false)
    ChatFeedModel.foldOptimistic(confirm, pairCid: "z", pending: false, into: &list)
    XCTAssertEqual(list.map { $0.text }, ["first", "mine", "later"], "confirmed message sorts by server id")
  }

  func testOptimisticCidCarriedAndIgnored() {
    // A MessagePayload carrying _cid decodes cleanly and never leaks the id into
    // content — native must carry-and-ignore it (Codable drops unknown-to-old keys).
    let json = #"{"text":"hello","name":"Bo","ts":5,"_cid":"unmatched"}"#.data(using: .utf8)!
    let p = try? JSONDecoder().decode(MessagePayload.self, from: json)
    XCTAssertEqual(p?.text, "hello", "_cid never leaks into the text")
    XCTAssertEqual(p?._cid, "unmatched", "the client id round-trips")
  }

  func testEditedMessage() {
    // Edited messages: the payload is the new text, edited_at is server-side.
    let original = MessagePayload(
      type: nil,
      uid: "user-eve-1",
      name: "Eve",
      text: "typo here",
      ts: 1700000005000,
      action: nil,
      attachments: nil,
      replyTo: nil
    )

    let edited = MessagePayload(
      type: nil,
      uid: "user-eve-1",
      name: "Eve",
      text: "no typo here",
      ts: 1700000005000,
      action: nil,
      attachments: nil,
      replyTo: nil
    )

    XCTAssertNotEqual(original.text, edited.text, "text should differ")
    XCTAssertEqual(original.ts, edited.ts, "sender clock should stay the same")
  }

  func testLegacyMessageNoUid() {
    // Older messages before uid was added — both web and native fall back to name.
    let payload = MessagePayload(
      type: nil,
      uid: nil,
      name: "Frank",
      text: "This is old",
      ts: 1699000000000,
      action: nil,
      attachments: nil,
      replyTo: nil
    )

    XCTAssertNil(payload.uid, "uid should be nil (legacy)")
    XCTAssertEqual(payload.name, "Frank", "name should be set for attribution")
    XCTAssertTrue(payload.isRenderableChat, "legacy messages are renderable")
  }

  // JSONDecoder round-trip: ensure payloads decode from JSON (from server blobs).
  func testDecodingFromJSON() throws {
    let json = """
    {
      "name": "Alice",
      "text": "Hello",
      "ts": 1700000000000,
      "uid": "user-alice-1",
      "attachments": [
        {
          "id": "blob-1",
          "name": "photo.jpg",
          "type": "image/jpeg",
          "w": 1920,
          "h": 1080
        }
      ]
    }
    """

    let data = json.data(using: .utf8)!
    let payload = try JSONDecoder().decode(MessagePayload.self, from: data)

    XCTAssertEqual(payload.name, "Alice")
    XCTAssertEqual(payload.text, "Hello")
    XCTAssertEqual(payload.attachments?.count, 1)
    XCTAssertEqual(payload.attachments?[0].id, "blob-1")
  }

  func testDecodingReactionFromJSON() throws {
    let json = """
    {
      "emoji": "👍",
      "count": 1,
      "mine": false
    }
    """

    let data = json.data(using: .utf8)!
    let reaction = try JSONDecoder().decode(Reaction.self, from: data)

    XCTAssertEqual(reaction.emoji, "👍")
    XCTAssertEqual(reaction.count, 1)
    XCTAssertFalse(reaction.isMine)
  }

  // The admin_warning_message vector (test/event-vectors/chat.json, #578):
  // an ordinary DM message whose payload carries warn:true. Same bubble,
  // distinct "notice from an admin" framing; the flag rides inside the
  // ciphertext, so the server never knows a warning from a hello.
  func testAdminWarningMessage() throws {
    let json = """
    {
      "name": "Root",
      "text": "A report was filed about your behaviour here. Please keep this space welcoming.",
      "ts": 1700000300000,
      "uid": "user-admin-1",
      "warn": true
    }
    """

    let data = json.data(using: .utf8)!
    let payload = try JSONDecoder().decode(MessagePayload.self, from: data)

    XCTAssertEqual(payload.name, "Root")
    XCTAssertEqual(payload.text,
                   "A report was filed about your behaviour here. Please keep this space welcoming.")
    XCTAssertEqual(payload.uid, "user-admin-1")
    XCTAssertTrue(payload.warn ?? false, "warn flag should decode true")
    XCTAssertTrue(payload.isRenderableChat, "a warning renders as an ordinary chat message")

    // An ordinary message decodes warn as nil — absent means not a warning.
    let plain = try JSONDecoder().decode(
      MessagePayload.self, from: #"{"name":"Alice","text":"hello"}"#.data(using: .utf8)!)
    XCTAssertNil(plain.warn, "absent warn should be nil, never false-positive")
  }

  func testDecodingWithMissingOptionalFields() throws {
    // The server may omit optional fields; decoder should handle gracefully.
    let json = """
    {
      "name": "Bob",
      "text": "Simple message"
    }
    """

    let data = json.data(using: .utf8)!
    let payload = try JSONDecoder().decode(MessagePayload.self, from: data)

    XCTAssertEqual(payload.name, "Bob")
    XCTAssertEqual(payload.text, "Simple message")
    XCTAssertNil(payload.uid, "missing uid should be nil")
    XCTAssertNil(payload.ts, "missing ts should be nil")
    XCTAssertNil(payload.attachments, "missing attachments should be nil")
  }

  // ---- thread-only replies (replyTo.thread) — the message_in_thread vector ----
  // A reply made IN a thread (the docked pane / thread view composer, "Reply
  // in thread") carries replyTo.thread:true inside the ciphertext. Native
  // decodes it as ReplyRef.thread, and the main feed's item list
  // (ChatFeedModel.mainFeedItems) leaves it out — Slack's model: the feed
  // shows the root's "N replies" tally, the reply lives in the thread view.
  // Read straight from test/event-vectors/chat.json, strictly: the keys ARE
  // the contract, so a missing vector or key fails here, never skips.

  func testThreadReplyVectorDecodesFlagAndHidesFromFeed() throws {
    let v = try ChatVectors.vector("message_in_thread")
    let payload = try ChatVectors.payload(v)

    // expected_native_fields.replyTo — every field, thread included.
    let native = try XCTUnwrap(v["expected_native_fields"] as? [String: Any],
                               "message_in_thread must carry expected_native_fields")
    XCTAssertEqual(payload.name, native["name"] as? String)
    XCTAssertEqual(payload.text, native["text"] as? String)
    XCTAssertEqual(payload.uid, native["uid"] as? String)
    XCTAssertEqual(payload.isRenderableChat, native["isRenderableChat"] as? Bool)
    let ref = try XCTUnwrap(native["replyTo"] as? [String: Any],
                            "expected_native_fields must carry replyTo")
    XCTAssertEqual(payload.replyTo?.id, (ref["id"] as? NSNumber)?.int64Value)
    XCTAssertEqual(payload.replyTo?.name, ref["name"] as? String)
    XCTAssertEqual(payload.replyTo?.snippet, ref["snippet"] as? String)
    let flag = try XCTUnwrap(ref["thread"] as? Bool,
                             "expected_native_fields.replyTo.thread is the contract")
    XCTAssertTrue(flag, "the vector is the flagged case")
    XCTAssertEqual(payload.replyTo?.thread, flag, "ReplyRef.thread decodes the flag")

    // expected_main_feed_visible, through the pure filter, with the ROOT
    // loaded (the tally's home — a root the transcript shows): the folded
    // reply is absent from the main feed's list. Nothing about the fold
    // changes — it is still a renderable chat message.
    let visible = try XCTUnwrap(v["expected_main_feed_visible"] as? Bool,
                                "message_in_thread must carry expected_main_feed_visible")
    let msg = try ChatVectors.message(v)
    let rootID = try XCTUnwrap(payload.replyTo?.id)
    let root = ChatFeedModel.Message(id: rootID, name: payload.replyTo?.name ?? "",
                                     text: payload.replyTo?.snippet ?? "", mine: false,
                                     at: msg.at - 1, edited: false)
    XCTAssertTrue(payload.isRenderableChat)
    XCTAssertTrue(ChatFeedModel.isThreadOnly(msg))
    XCTAssertEqual(ChatFeedModel.mainFeedItems([root, msg]).contains { $0.id == msg.id }, visible,
                   "mainFeedItems must agree with expected_main_feed_visible")
    XCTAssertFalse(visible, "the vector pins the hidden case")
    // Root NOT loaded (older than the loaded page): the reply degrades to an
    // inline bubble rather than rendering nowhere — thread_reply_root_unloaded
    // pins the sequence form of this in ReplyThreadVectorTests.
    XCTAssertEqual(ChatFeedModel.mainFeedItems([msg]).map(\.id), [msg.id],
                   "a thread reply with no loaded root stays in the feed")
  }

  func testThreadConvertPayloadDecodesAndIsNotChat() throws {
    // The wire shape of "Convert to thread", straight off the vector file: a
    // typed payload carrying {root, ids} and no text. It is neither renderable
    // chat nor an app event, which is exactly what makes it SAFE for an older
    // client — one that predates the type drops it and keeps showing the chain
    // inline (the degradation expected_main_feed_unconverted pins).
    let v = try ChatVectors.vector("convert_inline_chain_to_thread")
    let steps = try XCTUnwrap(v["message_sequence"] as? [[String: Any]])
    let step = try XCTUnwrap(steps.first { ($0["decrypted_payload"] as? [String: Any])?["type"] as? String == "threadconvert" },
                             "the vector must carry a threadconvert step")
    let p = try ChatVectors.payload(step)
    XCTAssertTrue(p.isThreadConvertEvent, "type: threadconvert")
    XCTAssertFalse(p.isRenderableChat, "never a bubble — an older client drops it")
    XCTAssertFalse(p.isReactionEvent)
    XCTAssertNil(p.text, "a conversion says nothing; it moves what was already said")
    XCTAssertEqual(p.root, 400)
    XCTAssertEqual(p.ids, [401, 402])
    // Round-trips: the payload we'd SEND encodes to the same fields.
    var sent = MessagePayload(type: "threadconvert", uid: p.uid, name: p.name, ts: p.ts)
    sent.root = p.root
    sent.ids = p.ids
    let data = try JSONEncoder().encode(sent)
    let back = try JSONDecoder().decode(MessagePayload.self, from: data)
    XCTAssertEqual(back.root, 400)
    XCTAssertEqual(back.ids, [401, 402])
    XCTAssertTrue(back.isThreadConvertEvent)
  }

  func testInlineReplyVectorStaysInFeed() throws {
    // The pre-thread wire shape — replyTo with no flag — is an inline quote
    // reply: it decodes thread == nil (never a false positive) and stays a
    // main-feed bubble.
    let v = try ChatVectors.vector("message_with_reply")
    let visible = try XCTUnwrap(v["expected_main_feed_visible"] as? Bool,
                                "message_with_reply must carry expected_main_feed_visible")
    let payload = try ChatVectors.payload(v)
    XCTAssertNotNil(payload.replyTo)
    XCTAssertNil(payload.replyTo?.thread, "no flag on the wire decodes nil")
    let msg = try ChatVectors.message(v)
    XCTAssertFalse(ChatFeedModel.isThreadOnly(msg))
    // Evaluated the way every single-message vector is: with the quoted
    // root seeded into the loaded window — and, unflagged, just as visible
    // without it.
    let rootID = try XCTUnwrap(payload.replyTo?.id)
    let root = ChatFeedModel.Message(id: rootID, name: payload.replyTo?.name ?? "",
                                     text: payload.replyTo?.snippet ?? "", mine: false,
                                     at: msg.at - 1, edited: false)
    XCTAssertEqual(ChatFeedModel.mainFeedItems([root, msg]).contains { $0.id == msg.id }, visible)
    XCTAssertEqual(ChatFeedModel.mainFeedItems([msg]).contains { $0.id == msg.id }, visible)
    XCTAssertTrue(visible, "the vector pins the visible case")
  }

  func testThreadFlagRoundTripsByteIdentically() throws {
    // History without the key re-encodes without it (an edit re-encrypts the
    // raw payload — the shape old clients wrote must come back unchanged);
    // a flagged ref keeps its true through a decode/encode/decode cycle.
    let plain = try JSONDecoder().decode(
      ReplyRef.self, from: #"{"id":1,"name":"A","snippet":"s"}"#.data(using: .utf8)!)
    XCTAssertNil(plain.thread)
    let plainOut = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
    XCTAssertFalse(plainOut.contains("thread"), "nil never appears on the wire: \(plainOut)")

    let flagged = plain.inThread()
    XCTAssertEqual(flagged.thread, true)
    XCTAssertEqual(flagged.id, plain.id)
    XCTAssertEqual(flagged.snippet, plain.snippet)
    let flaggedOut = String(decoding: try JSONEncoder().encode(flagged), as: UTF8.self)
    XCTAssertTrue(flaggedOut.contains(#""thread":true"#), "the flag rides inside replyTo: \(flaggedOut)")
    XCTAssertEqual(try JSONDecoder().decode(ReplyRef.self, from: Data(flaggedOut.utf8)).thread, true)

    // The whole payload survives an edit's re-encode (chat.js's {…raw, text}).
    let v = try ChatVectors.vector("message_in_thread")
    var payload = try ChatVectors.payload(v)
    payload.text = "In the thread (edited)"
    let again = try JSONDecoder().decode(MessagePayload.self, from: try JSONEncoder().encode(payload))
    XCTAssertEqual(again.replyTo?.thread, true, "an edit keeps the reply in its thread")
    XCTAssertEqual(again.replyTo?.id, payload.replyTo?.id)
  }
}
