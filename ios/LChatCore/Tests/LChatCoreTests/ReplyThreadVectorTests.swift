import XCTest
@testable import LChatCore

// 🤖 Cross-platform contract tests for reply-thread grouping — the native side
// of EVERY sequence vector in test/event-vectors/chat.json that carries
// `expected_threads` (today: `reply_thread_grouping` and
// `inline_reply_chain_is_not_a_thread`), plus `thread_reply_root_unloaded`.
// Web twin: test/event-vectors.test.mjs against chat.js's
// viewItems/quoteTarget/threadTarget/threadItems.
//
// The vector list is DERIVED, never hardcoded: a new vector with thread
// expectations must be checked on this side too, and a hardcoded list would
// let it pass on web while silently skipping natively.
//
// The contract: inline replies and threads are SEPARATE. A thread is its root
// plus the replies FLAGGED into it (replyTo.thread, pointing straight at the
// root) — nothing else. Plain quote replies, including a chain of them, stay
// inline in the feed, belong to no thread, and move no tally. A thread exists
// only because someone chose "Reply in Thread".
final class ReplyThreadVectorTests: XCTestCase {
  typealias Message = ChatFeedModel.Message

  // The reply_thread_grouping vector's message_sequence, folded. 101 and 103
  // are ordinary quote replies to root 100; 102 quotes reply 101 (a chain of
  // inline quotes); only 104 was made IN the thread.
  private func vectorMessages() -> [Message] {
    func raw(_ name: String, _ text: String) -> MessagePayload {
      var p = MessagePayload()
      p.name = name
      p.text = text
      return p
    }
    return [
      Message(id: 100, name: "Alice", text: "Hello everyone", mine: false,
              at: 1_700_000_000, edited: false, raw: raw("Alice", "Hello everyone")),
      Message(id: 101, name: "Bob", text: "Hi Alice", mine: false,
              at: 1_700_000_001, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone"),
              raw: raw("Bob", "Hi Alice")),
      // A chain of inline quotes: this one quotes reply 101, not the root. It
      // is NOT in 100's thread — it isn't in any thread.
      Message(id: 102, name: "Charlie", text: "Welcome!", mine: false,
              at: 1_700_000_002, edited: false,
              reply: ReplyRef(id: 101, name: "Bob", snippet: "Hi Alice"),
              raw: raw("Charlie", "Welcome!")),
      Message(id: 103, name: "Dana", text: "Good to be here", mine: false,
              at: 1_700_000_003, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone"),
              raw: raw("Dana", "Good to be here")),
      // Sent IN the thread (replyTo.thread): the only member of 100's thread —
      // it alone tallies, and the main feed leaves it out.
      Message(id: 104, name: "Erin", text: "Replying from inside the thread", mine: false,
              at: 1_700_000_004, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone", thread: true),
              raw: raw("Erin", "Replying from inside the thread")),
    ]
  }

  func testThreadGrouping() {
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)

    // expected_threads.roots: only the flagged reply belongs to a thread.
    XCTAssertNil(list.first { $0.id == 101 }?.threadRootID, "a quote reply is in no thread")
    XCTAssertNil(list.first { $0.id == 102 }?.threadRootID, "a chain of quote replies is still no thread")
    XCTAssertNil(list.first { $0.id == 103 }?.threadRootID)
    XCTAssertEqual(list.first { $0.id == 104 }?.threadRootID, 100, "the flagged reply names its root directly")
    XCTAssertNil(list.first { $0.id == 100 }?.threadRootID, "the root is not itself a reply")

    // expected_threads.reply_counts + first_reply: the tally counts thread
    // replies ONLY — the three inline replies add nothing.
    XCTAssertEqual(list.first { $0.id == 100 }?.replyCount, 1, "the root tallies its one thread reply")
    XCTAssertEqual(list.first { $0.id == 100 }?.firstReplyID, 104)
    XCTAssertEqual(list.first { $0.id == 101 }?.replyCount, 0, "an inline reply quoted by another wears no tally")
  }

  // ---- the quote card's thread link (web twin: chat.js threadLinkCount) ----
  // Only a THREAD reply's card ever links into a thread — and it only renders
  // in the feed at all when its root is paged out (thread_reply_root_unloaded).
  // A plain quote reply's card is a quote and a jump, nothing more.

  func testOnlyThreadRepliesWearAThreadLink() {
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)
    let root = list.first { $0.id == 100 }!
    for id: Int64 in [101, 102, 103] {
      let m = list.first { $0.id == id }!
      XCTAssertEqual(m.threadReplyCount, 0, "inline reply \(id) is in no thread, so there is no size to read")
      XCTAssertEqual(ChatFeedModel.threadLinkCount(m), 0, "…and its card stays a plain quote")
    }
    let inThread = list.first { $0.id == 104 }!
    XCTAssertEqual(inThread.threadReplyCount, root.replyCount, "a thread reply reads its root's tally")
    XCTAssertEqual(ChatFeedModel.threadLinkCount(inThread), 0,
                   "a thread of one is not a conversation to go and see")
    XCTAssertEqual(ChatFeedModel.threadLinkCount(root), 0,
                   "a root never wears one — it has the tally itself")
    XCTAssertEqual(ChatFeedModel.threadLinkCount(Message(id: 1, name: "Al", text: "hi", mine: false,
                                                         at: 1, edited: false)), 0,
                   "and a plain message has no thread to link to")
  }

  func testAThreadReplyShownInlineKeepsItsWayBack() {
    // The one case a thread link renders in the transcript: the root is paged
    // out, so both replies degrade to inline bubbles and each card is the way
    // back into the thread they belong to.
    var list = [
      Message(id: 51, name: "Cy", text: "in an old thread", mine: false, at: 101, edited: false,
              reply: ReplyRef(id: 7, name: "Al", snippet: "old root", thread: true)),
      Message(id: 52, name: "Al", text: "also in it", mine: false, at: 102, edited: false,
              reply: ReplyRef(id: 7, name: "Al", snippet: "old root", thread: true)),
    ]
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(ChatFeedModel.mainFeedItems(list).map(\.id), [51, 52],
                   "no loaded root to carry the tally — both show inline")
    XCTAssertEqual(list.map { ChatFeedModel.threadLinkCount($0) }, [2, 2],
                   "and each card reads the whole thread's size")
  }

  // The web twin is test/apps.test.mjs's "jumpReachNote" test, which pins the
  // same two sentences — a jump that can't land must read identically on
  // every platform, and must never be a silent no-op.
  func testJumpReachNoteAnswersEveryOutcome() {
    XCTAssertNil(ChatFeedModel.jumpReachNote(.found), "a landing has nothing to say")
    XCTAssertEqual(ChatFeedModel.jumpReachNote(.gone), "That message isn't available any more.")
    XCTAssertEqual(ChatFeedModel.jumpReachNote(.capped),
                   "That message is further back than this jump reaches — keep scrolling up for it.")
    XCTAssertNotEqual(ChatFeedModel.jumpReachNote(.gone), ChatFeedModel.jumpReachNote(.capped),
                      "'gone' is final; 'capped' means keep scrolling — never the same sentence")
  }

  func testReplyCountLabelPluralisesAndLocalises() {
    XCTAssertEqual(ChatFeedModel.replyCountLabel(1), "1 Reply", "never '1 Replies'")
    XCTAssertEqual(ChatFeedModel.replyCountLabel(2), "2 Replies")
    XCTAssertEqual(ChatFeedModel.replyCountLabel(1204), "\(1204.formatted(.number)) Replies",
                   "digits are locale-grouped")
  }

  // ---- thread-only replies vs the main feed (expected_main_feed) ------------
  // Driven straight from test/event-vectors/chat.json so the Swift side runs
  // the SAME sequences the web suite runs. Strict: expected_main_feed must be
  // present and name every message in the sequence — the keys are the
  // contract, a lagging JSON fails here rather than skipping.

  /// Every sequence vector that carries thread expectations, checked against
  /// the pure selectors: grouping, tallies, feed visibility, thread lists and
  /// the two compose verbs. `inline_reply_chain_is_not_a_thread` is the one
  /// that proves an inline chain produces NO thread and NO tally.
  ///
  /// The list comes from the JSON — every vector with `expected_threads` — so
  /// a vector added for the web can't quietly skip this side.
  func testSequenceVectorsPinTheThreadContract() throws {
    let all = try ChatVectors.all().filter {
      $0["expected_threads"] != nil && $0["message_sequence"] != nil
    }
    XCTAssertFalse(all.isEmpty, "chat.json must carry sequence vectors with expected_threads")
    for v in all {
      let name = (v["name"] as? String) ?? "?"
      // Conversions fold from the same sequence: the claim map, then its
      // projection onto the loaded window (applyConverts), then the tallies —
      // the model's own rollup order.
      let folded = try ChatVectors.sequence(v)
      var list = folded.messages
      ChatFeedModel.applyConverts(&list, folded.converts)
      ChatFeedModel.refreshReplyCounts(&list)

      // expected_threads: which messages are in a thread (0 = none), the
      // tallies, and the first thread reply.
      let threads = try XCTUnwrap(v["expected_threads"] as? [String: Any], "\(name) expected_threads")
      let roots = try XCTUnwrap(threads["roots"] as? [String: NSNumber])
      for (sid, root) in roots {
        // The web reads replyRoot, where "no thread" is 0; native leaves the
        // optional nil. Compare through the same zero so the JSON is one spec.
        XCTAssertEqual(list.first { $0.id == Int64(sid) }?.threadRootID ?? 0, root.int64Value,
                       "\(name): thread root of \(sid)")
      }
      let counts = try XCTUnwrap(threads["reply_counts"] as? [String: NSNumber])
      for (sid, n) in counts {
        XCTAssertEqual(list.first { $0.id == Int64(sid) }?.replyCount, n.intValue,
                       "\(name): reply count of \(sid)")
      }
      let first = try XCTUnwrap(threads["first_reply"] as? [String: NSNumber])
      for (sid, id) in first {
        XCTAssertEqual(list.first { $0.id == Int64(sid) }?.firstReplyID, id.int64Value,
                       "\(name): first reply of \(sid)")
      }

      // expected_thread_items: the thread view's list, root first.
      let items = try XCTUnwrap(v["expected_thread_items"] as? [String: Any], "\(name) expected_thread_items")
      for (key, want) in items {
        guard let root = Int64(key), let ids = want as? [NSNumber] else { continue } // "note" isn't a root
        XCTAssertEqual(ChatFeedModel.threadItems(in: list, root: root).map(\.id),
                       ids.map(\.int64Value), "\(name): threadItems(\(key))")
      }

      // expected_main_feed: every message's main-feed visibility, through the
      // pure filter — thread replies hidden, everything else (roots, inline
      // replies, inline chains) shown, in order.
      let feed = try XCTUnwrap(v["expected_main_feed"] as? [String: Bool],
                               "\(name) must carry expected_main_feed")
      let visible = ChatFeedModel.mainFeedItems(list)
      for m in list {
        let want = try XCTUnwrap(feed[String(m.id)], "expected_main_feed must name message \(m.id)")
        XCTAssertEqual(visible.contains { $0.id == m.id }, want, "\(name): main-feed visibility of \(m.id)")
      }
      XCTAssertEqual(visible.map(\.id), list.filter { feed[String($0.id)] == true }.map(\.id),
                     "\(name): the feed keeps server order")

      // expected_reply_targets: the two compose verbs, against the same state.
      let targets = try XCTUnwrap(v["expected_reply_targets"] as? [String: Any],
                                  "\(name) must carry expected_reply_targets")
      for (sid, want) in (targets["quote"] as? [String: [String: Any]]) ?? [:] {
        let m = try XCTUnwrap(list.first { $0.id == Int64(sid) })
        assertRef(ChatFeedModel.quoteTarget(for: m), want,
                  "\(name): quoteTarget(\(sid)) — plain Reply targets the exact message clicked")
      }
      for (sid, want) in (targets["thread"] as? [String: [String: Any]]) ?? [:] {
        let m = try XCTUnwrap(list.first { $0.id == Int64(sid) })
        assertRef(ChatFeedModel.threadTarget(in: list, for: m), want,
                  "\(name): threadTarget(\(sid)) — Reply in Thread targets the thread's root")
      }

      // expected_inline_chain: what "Convert to thread" would move from here —
      // the same question the menus ask to decide whether to offer the verb at
      // all. Empty means nothing hangs under that message (or it's already in
      // a thread), which is also what a converted chain leaves behind.
      for (key, want) in (v["expected_inline_chain"] as? [String: [NSNumber]]) ?? [:] {
        guard let root = Int64(key) else { continue }
        XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: list, root: root),
                       want.map(\.int64Value), "\(name): inlineChainIDs(\(key))")
      }
      // The folded `hasInlineChain` flag is a per-row shortcut for exactly that
      // walk (the containers build a menu for every row on screen and can't
      // afford it): they must agree on EVERY message, or a menu offers a verb
      // that does nothing — or hides one that would work.
      for m in list {
        XCTAssertEqual(m.hasInlineChain,
                       !ChatFeedModel.inlineChainIDs(in: list, root: m.id).isEmpty,
                       "\(name): hasInlineChain must equal the walk for \(m.id)")
      }

      // expected_main_feed_unconverted: the SAME sequence with the conversion
      // dropped — precisely what a client too old to know the payload type
      // does. It keeps showing the chain inline, the behaviour before this
      // shipped, and nothing breaks.
      if let want = v["expected_main_feed_unconverted"] as? [String: Bool] {
        var plain = try ChatVectors.sequence(v, skipConverts: true).messages
        ChatFeedModel.refreshReplyCounts(&plain)
        let visible = Set(ChatFeedModel.mainFeedItems(plain).map(\.id))
        for m in plain {
          let shown = try XCTUnwrap(want[String(m.id)],
                                    "\(name): expected_main_feed_unconverted must name \(m.id)")
          XCTAssertEqual(visible.contains(m.id), shown,
                         "\(name): an old client's feed — visibility of \(m.id)")
        }
      }
    }
  }

  // ---- "Convert to thread": the rules, hand-driven ------------------------
  // Web twins in test/apps.test.mjs ("chat: inlineChainIds …" and the three
  // that follow). The JSON-driven twin is the loop above.

  private func chainFixture() -> [Message] {
    func raw(_ text: String) -> MessagePayload {
      var p = MessagePayload()
      p.text = text
      return p
    }
    return [
      Message(id: 1, name: "Al", text: "root", mine: false, at: 1, edited: false, raw: raw("root")),
      Message(id: 2, name: "Bo", text: "re", mine: false, at: 2, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root"), raw: raw("re")),
      Message(id: 3, name: "Cy", text: "re-re", mine: false, at: 3, edited: false,
              reply: ReplyRef(id: 2, name: "Bo", snippet: "re"), raw: raw("re-re")),
      Message(id: 4, name: "Di", text: "aside", mine: false, at: 4, edited: false, raw: raw("aside")),
    ]
  }

  func testInlineChainIDsGathersTheChainAndOnlyThat() {
    let msgs = chainFixture()
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 1), [2, 3],
                   "the reply and the reply to it; the unrelated aside stays put")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 2), [3],
                   "from mid-chain, only what hangs below")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 3), [],
                   "nothing under the last reply — so the verb isn't offered")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 4), [],
                   "and none at all under a message nobody answered")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 99), [],
                   "an unloaded message has no chain we can see")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs, root: 0), [], "0 is never a root")
    // A reply made IN a thread is not inline conversation — it's already
    // somewhere — and a bubble inside a thread has no chain at all, which is
    // what keeps the verb off the thread view's menus.
    var withThread = msgs
    withThread.append(Message(id: 5, name: "Al", text: "in thread", mine: false, at: 5, edited: false,
                              reply: ReplyRef(id: 4, name: "Di", snippet: "aside", thread: true)))
    withThread.append(Message(id: 6, name: "Bo", text: "quotes it", mine: false, at: 6, edited: false,
                              reply: ReplyRef(id: 5, name: "Al", snippet: "in thread")))
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: withThread, root: 4), [],
                   "the thread reply under it is in a thread already")
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: withThread, root: 5), [],
                   "and a message inside a thread has no inline chain to convert")
    // A pending optimistic copy can't be converted: the server has never heard
    // of its id, so no other client could resolve it.
    var pending = Message(id: 1 << 62, name: "Me", text: "sending", mine: true, at: 9, edited: false,
                          reply: ReplyRef(id: 3, name: "Cy", snippet: "re-re"))
    pending.pending = true
    XCTAssertEqual(ChatFeedModel.inlineChainIDs(in: msgs + [pending], root: 1), [2, 3],
                   "the in-flight reply isn't in the chain until it confirms")
    // …and the folded flag agrees, including about the pending copy's target:
    // offering a verb that would move nothing is the bug this pins.
    var withPending = msgs + [pending]
    ChatFeedModel.refreshReplyCounts(&withPending)
    XCTAssertEqual(withPending.map(\.hasInlineChain), [true, true, false, false, false],
                   "only 1 and 2 have an inline chain under them")
  }

  func testClaimConvertsIsOrderIndependentAndIdempotent() {
    var claims: [Int64: ChatFeedModel.ThreadConvert] = [:]
    XCTAssertTrue(ChatFeedModel.claimConverts(&claims, root: 1, ids: [2, 3], at: 50))
    XCTAssertEqual(claims[2], ChatFeedModel.ThreadConvert(root: 1, at: 50))
    XCTAssertFalse(ChatFeedModel.claimConverts(&claims, root: 1, ids: [2, 3], at: 50),
                   "re-folding the same event changes nothing (history + live echo)")
    XCTAssertFalse(ChatFeedModel.claimConverts(&claims, root: 9, ids: [2], at: 70),
                   "a LATER conversion can't steal a message from an earlier one")
    XCTAssertTrue(ChatFeedModel.claimConverts(&claims, root: 9, ids: [2], at: 40),
                  "an EARLIER one wins, whichever order they arrive in")
    XCTAssertEqual(claims[2], ChatFeedModel.ThreadConvert(root: 9, at: 40))
    XCTAssertEqual(claims[3], ChatFeedModel.ThreadConvert(root: 1, at: 50),
                   "…and leaves its neighbours alone")
    var fresh: [Int64: ChatFeedModel.ThreadConvert] = [:]
    XCTAssertFalse(ChatFeedModel.claimConverts(&fresh, root: 1, ids: [1], at: 50),
                   "a root is never inside its own thread")
    XCTAssertFalse(ChatFeedModel.claimConverts(&fresh, root: 1, ids: [], at: 50),
                   "an empty conversion is a no-op")
  }

  func testAConversionOnlyMovesMessagesThatHangOffItsRoot() {
    // The sender's id list is a CLAIM, checked by the receiver against the
    // messages themselves. Otherwise the event would be "move any N messages
    // under any root" — and since a conversion renders no bubble, the oldest
    // claim wins forever, and deleting the convert row is not an undo, one
    // crafted payload could quietly hide unrelated messages under an old root.
    // Web twin: "a conversion can only move messages that actually hang off its
    // root" in apps.test.mjs; JSON twin: convert_unrelated_ids_are_ignored.
    var list = chainFixture() // 1 root, 2→1, 3→2, 4 unrelated
    list.append(Message(id: 5, name: "Al", text: "elsewhere", mine: false, at: 5, edited: false))
    var claims: [Int64: ChatFeedModel.ThreadConvert] = [:]
    ChatFeedModel.claimConverts(&claims, root: 1, ids: [2, 3, 4, 5], at: 50)
    ChatFeedModel.applyConverts(&list, claims)
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(ChatFeedModel.threadItems(in: list, root: 1).map(\.id), [1, 2, 3],
                   "only the real chain moved")
    XCTAssertEqual(ChatFeedModel.mainFeedItems(list).map(\.id), [1, 4, 5],
                   "the unrelated messages never left the feed")
    XCTAssertEqual(list.first { $0.id == 1 }?.replyCount, 2,
                   "and the tally counts only what moved")
    // A claimed message that hasn't arrived yet has no quote to check, so it
    // stays inline until it does — the same degradation as an unloaded root.
    var partial = Array(chainFixture().prefix(2)) // 3 not loaded
    ChatFeedModel.applyConverts(&partial, claims)
    ChatFeedModel.refreshReplyCounts(&partial)
    XCTAssertEqual(ChatFeedModel.threadItems(in: partial, root: 1).map(\.id), [1, 2],
                   "3 isn't here to be checked")
  }

  func testClaimConvertsCapsOneEventsIDs() {
    // The server caps a blob at 64KB and can't read it, so a hostile client
    // could name thousands of ids in one event — and the claim map is never
    // pruned. Web twin: "a conversion's id list is capped…" in apps.test.mjs.
    var claims: [Int64: ChatFeedModel.ThreadConvert] = [:]
    ChatFeedModel.claimConverts(&claims, root: 1, ids: Array(1000..<6000), at: 9)
    XCTAssertEqual(claims.count, ChatFeedModel.maxConvertIDs,
                   "capped, far above any real chain")
    XCTAssertEqual(ChatFeedModel.maxConvertIDs, 2000, "and the same cap the web uses")
  }

  func testConvertedRootsFlattensNestingAndDropsCycles() {
    // Threads don't nest: a claim whose root was itself converted resolves
    // through to the outermost root.
    let nested: [Int64: ChatFeedModel.ThreadConvert] = [
      2: .init(root: 1, at: 10), 3: .init(root: 2, at: 20), 4: .init(root: 3, at: 30),
    ]
    XCTAssertEqual(ChatFeedModel.convertedRoots(nested), [2: 1, 3: 1, 4: 1])
    // A cycle can only come from a made-up payload (a real reply's id is
    // always higher than what it quotes). It terminates, and nothing moves.
    XCTAssertEqual(ChatFeedModel.convertedRoots([1: .init(root: 2, at: 10),
                                                 2: .init(root: 1, at: 20)]), [:])
    XCTAssertEqual(ChatFeedModel.convertedRoots([:]), [:])
  }

  func testApplyConvertsMovesTheChainIntoAThread() {
    var list = chainFixture()
    var claims: [Int64: ChatFeedModel.ThreadConvert] = [:]
    ChatFeedModel.claimConverts(&claims, root: 1, ids: [2, 3], at: 50)
    ChatFeedModel.applyConverts(&list, claims)
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(ChatFeedModel.threadItems(in: list, root: 1).map(\.id), [1, 2, 3],
                   "the chain reads as a thread, root first, in server order")
    XCTAssertEqual(ChatFeedModel.mainFeedItems(list).map(\.id), [1, 4],
                   "the replies leave the transcript; the root keeps its place")
    XCTAssertEqual(list.first { $0.id == 1 }?.replyCount, 2,
                   "and wears the tally they moved into")
    // Conversion never rewrites a message: the converted replies keep their own
    // quote cards, so the chain's internal "who answered whom" stays legible.
    XCTAssertEqual(list.first { $0.id == 3 }?.reply?.id, 2)
    let moved = try? XCTUnwrap(list.first { $0.id == 3 })
    XCTAssertEqual(ChatFeedModel.threadTarget(in: list, for: moved!).id, 1,
                   "Reply in Thread on a converted message continues the thread it moved into")
    // Root paged out: they degrade back to inline bubbles, exactly as a
    // flagged thread reply does — the tally lives on a loaded root.
    var rootless = Array(list.dropFirst())
    ChatFeedModel.refreshReplyCounts(&rootless)
    XCTAssertEqual(ChatFeedModel.mainFeedItems(rootless).map(\.id), [2, 3, 4],
                   "with no root loaded to carry the tally, they show inline")
    // …and the unloaded root is named by nothing rather than by the wrong
    // message: a flagged reply's ref IS its root's snapshot, but a converted
    // message's ref is whatever it quoted.
    let stranded = ChatFeedModel.threadTarget(in: rootless, for: rootless[1])
    XCTAssertEqual(stranded.id, 1)
    XCTAssertNil(stranded.name, "a converted message carries the root's id alone")
    XCTAssertNil(stranded.snippet)
    let flagged = [Message(id: 9, name: "Cy", text: "in thread", mine: false, at: 9, edited: false,
                           reply: ReplyRef(id: 1, name: "Al", snippet: "root", thread: true))]
    XCTAssertEqual(ChatFeedModel.threadTarget(in: flagged, for: flagged[0]).name, "Al",
                   "a flagged reply still stands in for its unloaded root")
  }

  func testConvertConfirmSaysWhatMovesAndThatItIsOneWay() {
    XCTAssertEqual(ChatFeedModel.convertConfirm(1),
                   "Move this reply into a thread? Everyone will see the conversation there instead of in the chat, and this can't be undone.")
    XCTAssertTrue(ChatFeedModel.convertConfirm(3).contains("these 3 replies"), "never 'these 3 reply'")
    XCTAssertTrue(ChatFeedModel.convertConfirm(1204).contains("these \(1204.formatted(.number)) replies"),
                  "digits are locale-grouped, like every displayed count")
  }

  func testConvertLineNamesTheActorAndPluralises() {
    // The chat-list line: web twin convertLine in test/format.test.mjs.
    XCTAssertEqual(convertLine("James", 3), "James moved 3 replies into a thread")
    XCTAssertEqual(convertLine("You", 1), "You moved a reply into a thread", "never '1 replies'")
    XCTAssertEqual(convertLine("", 2), "Someone moved 2 replies into a thread")
  }

  // ---- the Threads list (expected_thread_list) -----------------------------

  /// Every vector carrying `expected_thread_list`, against the pure selector:
  /// one row per thread root, newest activity first, with the line each row is
  /// headed by. Its own loop rather than a clause in the grouping test above,
  /// because `thread_reply_root_unloaded` carries no `expected_threads` — and
  /// that vector is the whole point of `root_loaded`.
  ///
  /// This is the twin of the web's "chat threads list: …" tests in
  /// test/event-vectors.test.mjs: same file, same sequences, same expected
  /// rows, so a Threads list that drifts on one platform fails on the other.
  func testThreadListVectorsPinTheListAndItsOrder() throws {
    let all = try ChatVectors.all().filter { $0["expected_thread_list"] != nil }
    XCTAssertFalse(all.isEmpty, "chat.json must carry expected_thread_list vectors")
    for v in all {
      let name = (v["name"] as? String) ?? "?"
      let folded = try ChatVectors.sequence(v)
      var list = folded.messages
      ChatFeedModel.applyConverts(&list, folded.converts)
      ChatFeedModel.refreshReplyCounts(&list)

      let spec = try XCTUnwrap(v["expected_thread_list"] as? [String: Any])
      let want = try XCTUnwrap(spec["rows"] as? [[String: Any]], "\(name) expected_thread_list.rows")
      let got = ChatFeedModel.threadListItems(list)
      XCTAssertEqual(got.count, want.count, "\(name): the list's row count")
      for (row, expected) in zip(got, want) {
        let root = (expected["root"] as? NSNumber)?.int64Value
        XCTAssertEqual(row.rootID, root, "\(name): row order / root")
        XCTAssertEqual(row.rootLoaded, expected["root_loaded"] as? Bool, "\(name): row \(row.rootID) root_loaded")
        XCTAssertEqual(row.name, expected["name"] as? String, "\(name): row \(row.rootID) name")
        XCTAssertEqual(row.snippet, expected["snippet"] as? String, "\(name): row \(row.rootID) snippet")
        XCTAssertEqual(row.count, (expected["count"] as? NSNumber)?.intValue, "\(name): row \(row.rootID) count")
      }
      // A row's tally IS its root's tally — the same number the bubble wears,
      // so the list and the transcript can never disagree about a thread's size.
      for row in got where row.rootLoaded {
        XCTAssertEqual(list.first { $0.id == row.rootID }?.replyCount, row.count,
                       "\(name): row \(row.rootID) counts what its root tallies")
      }
    }
  }

  /// A still-pending optimistic reply is the newest thing in its thread, so the
  /// thread you just replied in goes to the top — the same rule that keeps a
  /// pending copy last inside a thread's own list. Hand-driven: the vectors
  /// fold server frames and have no pending copies to carry. Web twin:
  /// "chat: threadListItems floats a thread with a still-pending reply to the
  /// top" in test/apps.test.mjs.
  func testThreadListFloatsAPendingReplyToTheTop() {
    func raw(_ text: String) -> MessagePayload {
      var p = MessagePayload()
      p.text = text
      return p
    }
    var a = Message(id: 1, name: "Al", text: "first root", mine: false, at: 1, edited: false, raw: raw("first root"))
    var b = Message(id: 2, name: "Bo", text: "second root", mine: false, at: 2, edited: false, raw: raw("second root"))
    let older = Message(id: 3, name: "Cy", text: "in thread 1", mine: false, at: 3, edited: false,
                        reply: ReplyRef(id: 1, name: "Al", snippet: "first root", thread: true), raw: raw("in thread 1"))
    let newer = Message(id: 4, name: "Cy", text: "in thread 2", mine: false, at: 4, edited: false,
                        reply: ReplyRef(id: 2, name: "Bo", snippet: "second root", thread: true), raw: raw("in thread 2"))
    a.replyCount = 1
    b.replyCount = 1
    XCTAssertEqual(ChatFeedModel.threadListItems([a, b, older, newer]).map(\.rootID), [2, 1],
                   "newest reply first: thread 2 leads")

    // Now answer the older thread, optimistically — no server id yet.
    var pending = Message(id: 1 << 62, name: "Me", text: "just sent", mine: true, at: 5, edited: false,
                          reply: ReplyRef(id: 1, name: "Al", snippet: "first root", thread: true), raw: raw("just sent"))
    pending.pending = true
    let rows = ChatFeedModel.threadListItems([a, b, older, newer, pending])
    XCTAssertEqual(rows.map(\.rootID), [1, 2], "the thread you just replied in is top of the list")
    XCTAssertEqual(rows.first?.count, 2, "the pending copy counts — it is visibly in the thread")
  }

  /// The empty case the containers gate on: no thread, no rows, so the menu
  /// offers no Threads entry at all.
  func testThreadListIsEmptyWithoutThreads() {
    XCTAssertTrue(ChatFeedModel.threadListItems([]).isEmpty, "an empty window has no threads")
    XCTAssertTrue(ChatFeedModel.threadListItems(chainFixture()).isEmpty,
                  "a chat of nothing but inline quote replies has no threads at all")
  }

  private func assertRef(_ got: ReplyRef, _ want: [String: Any], _ label: String) {
    XCTAssertEqual(got.id, (want["id"] as? NSNumber)?.int64Value, "\(label) — id")
    XCTAssertEqual(got.name, want["name"] as? String, "\(label) — name")
    XCTAssertEqual(got.snippet, want["snippet"] as? String, "\(label) — snippet")
  }

  func testThreadReplyWithUnloadedRootStaysInFeed() throws {
    // thread_reply_root_unloaded: the hide is ROOT-AWARE. A thread reply
    // whose root is older than the loaded page can't tally anywhere (the
    // tally lives on a loaded root), so it degrades to an inline bubble
    // rather than rendering nowhere — and collapses into the tally the
    // moment its root pages in.
    let v = try ChatVectors.vector("thread_reply_root_unloaded")
    let sequence = try XCTUnwrap(v["message_sequence"] as? [[String: Any]])
    var list = try sequence.map(ChatVectors.message)
    ChatFeedModel.refreshReplyCounts(&list)
    let feed = try XCTUnwrap(v["expected_main_feed"] as? [String: Bool],
                             "thread_reply_root_unloaded must carry expected_main_feed")
    let reply = try XCTUnwrap(list.first, "the vector holds the flagged reply")
    let rootID = try XCTUnwrap(reply.reply?.id)
    XCTAssertTrue(ChatFeedModel.isThreadOnly(reply), "the vector's premise: a flagged reply…")
    XCTAssertFalse(list.contains { $0.id == rootID }, "…whose root is NOT loaded")

    let visible = ChatFeedModel.mainFeedItems(list)
    for m in list {
      let want = try XCTUnwrap(feed[String(m.id)], "expected_main_feed must name message \(m.id)")
      XCTAssertEqual(visible.contains { $0.id == m.id }, want, "main-feed visibility of \(m.id)")
      XCTAssertTrue(want, "the vector pins the degrade-to-inline case")
    }

    // The root paging in flips it: hidden from the feed, tallied on the root.
    var withRoot = list
    withRoot.insert(Message(id: rootID, name: "Alice", text: "Hello everyone", mine: false,
                            at: reply.at - 5, edited: false), at: 0)
    ChatFeedModel.refreshReplyCounts(&withRoot)
    XCTAssertEqual(ChatFeedModel.mainFeedItems(withRoot).map(\.id), [rootID],
                   "with the root loaded the reply collapses into the tally")
    XCTAssertEqual(withRoot.first { $0.id == rootID }?.replyCount, 1)
    XCTAssertEqual(ChatFeedModel.threadItems(in: withRoot, root: rootID).map(\.id), [rootID, reply.id])
  }

  // ---- the notification tap's thread landing (unreadThreadJump) ------------
  // A push for a thread-only reply routes at thread granularity, so the
  // container asks this: is EVERY unread hidden in a thread? Only then does
  // it open one — a visible unread means the feed's own anchor (which lands
  // on the OLDEST unread) is already right, and a thread opened over it
  // would cover the messages the reader came for.

  private func unreadFixture() -> (visible: Message, hiddenOld: Message, hiddenNew: Message, root: Message) {
    let root = Message(id: 10, name: "Al", text: "root", mine: false, at: 100, edited: false)
    let visible = Message(id: 11, name: "Bo", text: "inline unread", mine: false, at: 200, edited: false)
    let hiddenOld = Message(id: 12, name: "Cy", text: "thread unread", mine: false, at: 210,
                            edited: false, reply: ReplyRef(id: 10, name: "Al", snippet: "root", thread: true))
    let hiddenNew = Message(id: 13, name: "Di", text: "newer thread unread", mine: false, at: 220,
                            edited: false, reply: ReplyRef(id: 10, name: "Al", snippet: "root", thread: true))
    return (visible, hiddenOld, hiddenNew, root)
  }

  func testUnreadThreadJumpOnlyWhenNothingVisibleIsUnread() {
    let f = unreadFixture()
    let cutoff: Int64 = 150 // the pre-tap watermark: the root is read, the rest aren't

    // Every unread hidden in a thread → the newest of them is the landing.
    let allHidden = [f.root, f.hiddenOld, f.hiddenNew]
    XCTAssertEqual(ChatFeedModel.unreadThreadJump(in: allHidden,
                                                  feed: ChatFeedModel.mainFeedItems(allHidden),
                                                  since: cutoff), 13,
                   "all unreads are in threads — open the newest one's")

    // A visible unread among them → hands off to the feed's own anchor, even
    // though the NEWEST unread is a thread reply (the reported bug).
    let mixed = [f.root, f.visible, f.hiddenOld, f.hiddenNew]
    XCTAssertNil(ChatFeedModel.unreadThreadJump(in: mixed,
                                                feed: ChatFeedModel.mainFeedItems(mixed),
                                                since: cutoff),
                 "an unread in the transcript means the feed's anchor owns this open")

    // Nothing unread at all → nothing to do.
    XCTAssertNil(ChatFeedModel.unreadThreadJump(in: allHidden,
                                                feed: ChatFeedModel.mainFeedItems(allHidden),
                                                since: 999),
                 "no unread above the cutoff")
  }

  func testUnreadThreadJumpIgnoresMineAndRootlessReplies() {
    let f = unreadFixture()
    // My own message above the cutoff is not an unread — it must neither
    // trigger a landing nor block one.
    var mine = f.visible
    mine.mine = true
    let withMine = [f.root, mine, f.hiddenNew]
    XCTAssertEqual(ChatFeedModel.unreadThreadJump(in: withMine,
                                                  feed: ChatFeedModel.mainFeedItems(withMine),
                                                  since: 150), 13,
                   "my own send doesn't count as a visible unread")

    // A thread reply whose root ISN'T loaded renders inline (mainFeedItems)
    // — so it's a visible unread, and no thread opens over it.
    let rootless = [f.hiddenNew]
    XCTAssertNil(ChatFeedModel.unreadThreadJump(in: rootless,
                                                feed: ChatFeedModel.mainFeedItems(rootless),
                                                since: 150),
                 "root unloaded — the reply is an ordinary bubble in the feed")
  }

  @MainActor
  func testMainFeedItemsKeepsNeighboursAdjacent() {
    // A hidden reply between two feed messages: the visible list has them
    // side by side, so sender-run grouping and day separators computed over
    // it (the containers read `previous` off the visible list) see them as
    // neighbours — a thread reply never splits a run in the transcript.
    var raw = MessagePayload()
    raw.uid = "user-al-1"
    let a = Message(id: 1, name: "Al", text: "one", mine: false, at: 1, edited: false, raw: raw)
    let inThread = Message(id: 2, name: "Bo", text: "in thread", mine: false, at: 2, edited: false,
                           reply: ReplyRef(id: 1, name: "Al", snippet: "one", thread: true))
    let b = Message(id: 3, name: "Al", text: "two", mine: false, at: 3, edited: false, raw: raw)
    let inline = Message(id: 4, name: "Cy", text: "quote reply", mine: false, at: 4, edited: false,
                         reply: ReplyRef(id: 1, name: "Al", snippet: "one"))
    let feed = ChatFeedModel.mainFeedItems([a, inThread, b, inline])
    XCTAssertEqual(feed.map(\.id), [1, 3, 4], "thread-only hidden; roots and inline replies stay")
    XCTAssertTrue(ChatFeedModel.sameSender(feed[0], feed[1]),
                  "the two feed messages group as one run across the hidden reply")
    XCTAssertEqual(ChatFeedModel.mainFeedItems([]).map(\.id), [], "empty in, empty out")
    // Root-aware: the same thread reply with its root NOT loaded stays inline.
    XCTAssertEqual(ChatFeedModel.mainFeedItems([inThread, b, inline]).map(\.id), [2, 3, 4],
                   "no loaded root to carry the tally — the reply shows inline")
    // The root is the one the flag POINTS AT — no walking. A flagged reply
    // quoting an inline reply is hidden by THAT message being loaded.
    let chained = Message(id: 5, name: "Di", text: "chain", mine: false, at: 5, edited: false,
                          reply: ReplyRef(id: 4, name: "Cy", snippet: "quote reply", thread: true))
    XCTAssertEqual(ChatFeedModel.mainFeedItems([a, inline, chained]).map(\.id), [1, 4],
                   "its root 4 is loaded — hidden, tallying on 4")
    XCTAssertEqual(ChatFeedModel.mainFeedItems([a, chained]).map(\.id), [1, 5],
                   "root 4 not loaded — shown inline, whatever else is")
  }

  #if DEBUG
  @MainActor
  func testFeedMessagesMirrorsTheFold() {
    // The model's published main-feed list tracks every publish of the fold
    // (didSet), so the containers never filter for themselves.
    let inst = SavedInstance(origin: "https://example.invalid", deviceToken: "tok",
                             screenName: "Paul", userPub: "", userPriv: "")
    let thread = ChatThread(id: "t1", kind: "dm", title: "Eleven", preview: "",
                            lastAt: 0, unread: false, pinned: false, hidden: false,
                            members: [], threadKeyB64: "")
    let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)
    model._testInject(messages: list)
    XCTAssertEqual(model.messages.map(\.id), [100, 101, 102, 103, 104])
    XCTAssertEqual(model.feedMessages.map(\.id), [100, 101, 102, 103],
                   "the feed list is the fold minus thread-only replies")
    XCTAssertEqual(model.feedMessages.first { $0.id == 100 }?.replyCount, 1,
                   "the root's tally counts the hidden thread reply — and only it")
  }
  #endif

  // ---- the two compose verbs, hand-built (the JSON twin is above) ----------

  func testQuoteTargetIsAlwaysTheExactMessage() {
    let list = vectorMessages()

    // Plain Reply on a chain reply quotes THAT reply — no root walk. This is
    // the change: it used to stage root 100 and silently join a thread.
    let onChain = ChatFeedModel.quoteTarget(for: list.first { $0.id == 102 }!)
    XCTAssertEqual(onChain.id, 102)
    XCTAssertEqual(onChain.name, "Charlie")
    XCTAssertEqual(onChain.snippet, "Welcome!")

    // Even inside a thread the plain verb quotes the bubble it was tapped on.
    XCTAssertEqual(ChatFeedModel.quoteTarget(for: list.first { $0.id == 104 }!).id, 104)

    // A non-reply quotes itself, as it always did.
    let fresh = ChatFeedModel.quoteTarget(for: list.first { $0.id == 100 }!)
    XCTAssertEqual(fresh.id, 100)
    XCTAssertEqual(fresh.name, "Alice")
    XCTAssertEqual(fresh.snippet, "Hello everyone")
  }

  func testThreadTargetContinuesAThreadOrStartsOne() {
    let list = vectorMessages()

    // Already in a thread → its ROOT, snapshotted fresh.
    let inThread = ChatFeedModel.threadTarget(in: list, for: list.first { $0.id == 104 }!)
    XCTAssertEqual(inThread.id, 100)
    XCTAssertEqual(inThread.name, "Alice")
    XCTAssertEqual(inThread.snippet, "Hello everyone")

    // In no thread → the message itself becomes the new thread's root, whether
    // it's a plain message, a quote reply, or the deep end of a quote chain.
    for id: Int64 in [100, 101, 102, 103] {
      XCTAssertEqual(ChatFeedModel.threadTarget(in: list, for: list.first { $0.id == id }!).id, id,
                     "\(id) is in no thread, so Reply in Thread roots a new one on it")
    }
  }

  func testUnloadedThreadRootFallsBackToQuotedRef() {
    // The root scrolled out of the loaded window: keep the frozen snapshot the
    // reply carries, so a reply staged from here still lands in the thread.
    var list = [
      Message(id: 200, name: "Eve", text: "Late reply", mine: false,
              at: 1_700_000_010, edited: false,
              reply: ReplyRef(id: 42, name: "Old Root", snippet: "long ago", thread: true)),
    ]
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(list[0].threadRootID, 42, "an unloaded root is still the thread it points at")

    let target = ChatFeedModel.threadTarget(in: list, for: list[0])
    XCTAssertEqual(target.id, 42)
    XCTAssertEqual(target.name, "Old Root")
    XCTAssertEqual(target.snippet, "long ago")

    // The SAME message with no flag is in no thread at all: Reply in Thread
    // roots one on it, and it never tallies on 42.
    var inline = [list[0]]
    inline[0].reply = ReplyRef(id: 42, name: "Old Root", snippet: "long ago")
    ChatFeedModel.refreshReplyCounts(&inline)
    XCTAssertNil(inline[0].threadRootID, "an inline reply belongs to no thread, loaded root or not")
    XCTAssertEqual(ChatFeedModel.threadTarget(in: inline, for: inline[0]).id, 200)
  }

  // threadItems — the thread view's selector; web twin: test/apps.test.mjs
  // "threadItems selects a root's thread — the flagged replies and nothing else".
  private func threadItemsFixture() -> [Message] {
    [
      Message(id: 1, name: "Al", text: "root", mine: false, at: 1, edited: false),
      Message(id: 2, name: "Bo", text: "aside", mine: false, at: 2, edited: false),
      Message(id: 3, name: "Cy", text: "re", mine: false, at: 3, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root", thread: true)),
      Message(id: 4, name: "Al", text: "re-re", mine: false, at: 4, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root", thread: true)),
      Message(id: 5, name: "Bo", text: "other thread", mine: false, at: 5, edited: false,
              reply: ReplyRef(id: 2, name: "Bo", snippet: "aside", thread: true)),
      // A plain quote reply to the SAME root: it stacks inline in the feed and
      // is not in the thread — nobody chose to put it there.
      Message(id: 6, name: "Di", text: "inline quote", mine: false, at: 6, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root")),
    ]
  }

  func testThreadItemsSelectsTheFlaggedRepliesOnly() {
    let msgs = threadItemsFixture()
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).map(\.id), [1, 3, 4],
                   "root first, then its thread in server order; asides, other threads and the inline quote reply stay out")
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 2).map(\.id), [2, 5],
                   "the other thread folds on its own root")
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 0).map(\.id), [],
                   "id 0 is never a thread root")
  }

  func testAnInlineReplyChainIsNotAThread() {
    // The regression the two-verb split exists to prevent: replying to a reply
    // used to root-resolve and silently join (or invent) a thread.
    var chain = [
      Message(id: 1, name: "Al", text: "root", mine: false, at: 1, edited: false),
      Message(id: 2, name: "Bo", text: "re", mine: false, at: 2, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root")),
      Message(id: 3, name: "Cy", text: "re-re", mine: false, at: 3, edited: false,
              reply: ReplyRef(id: 2, name: "Bo", snippet: "re")),
    ]
    ChatFeedModel.refreshReplyCounts(&chain)
    XCTAssertEqual(ChatFeedModel.threadItems(in: chain, root: 1).map(\.id), [1],
                   "the root's thread is just the root — the chain isn't in it")
    XCTAssertEqual(ChatFeedModel.threadItems(in: chain, root: 2).map(\.id), [2],
                   "and the middle reply has no thread of its own either")
    XCTAssertEqual(ChatFeedModel.mainFeedItems(chain).map(\.id), [1, 2, 3],
                   "all three stack inline in the feed")
    XCTAssertEqual(chain.map(\.replyCount), [0, 0, 0], "and NOTHING wears a tally")
    XCTAssertEqual(chain.map { ChatFeedModel.threadLinkCount($0) }, [0, 0, 0],
                   "no quote card doubles as a thread link")
  }

  func testThreadItemsSortPendingCopiesLast() {
    // A just-sent reply's optimistic copy sits at the BOTTOM of the thread
    // until its echo confirms it — never ahead of the root or a confirmed
    // reply (the web's bySidPendingLast; its thread-view "blink" came from a
    // pending copy sorting above the root). Holds whatever id the copy
    // carries: the native synthetic id (1<<62) and a web-style 0 alike.
    var msgs = threadItemsFixture()
    var synthetic = Message(id: 1 << 62, name: "Me", text: "sending", mine: true, at: 9,
                            edited: false, reply: ReplyRef(id: 1, name: "Al", snippet: "root", thread: true))
    synthetic.pending = true
    synthetic.cid = "c1"
    var zero = Message(id: 0, name: "Me", text: "also sending", mine: true, at: 9,
                       edited: false, reply: ReplyRef(id: 1, name: "Al", snippet: "root", thread: true))
    zero.pending = true
    zero.cid = "c2"
    msgs.insert(zero, at: 0)
    msgs.append(synthetic)
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).map(\.id), [1, 3, 4, 0, 1 << 62],
                   "root, confirmed replies in server order, then the pending copies")
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).first?.id, 1,
                   "the root is always first, whatever a pending copy's id")
  }

  func testThreadReplyCountCountsAnswersNotRows() {
    // The thread view renders root and replies as ONE list, so rows ≠ replies:
    // a thread nobody has answered is one row and must still read "0 Replies",
    // never "1 Reply". Web twin: threadReplyCount in test/apps.test.mjs.
    let msgs = threadItemsFixture()
    let thread = ChatFeedModel.threadItems(in: msgs, root: 1) // [1, 3, 4]
    XCTAssertEqual(ChatFeedModel.threadReplyCount(thread, root: 1), 2, "root + two answers")
    let unanswered = Array(thread.prefix(1))
    XCTAssertEqual(ChatFeedModel.threadReplyCount(unanswered, root: 1), 0,
                   "just the root — nobody has replied")
    XCTAssertEqual(ChatFeedModel.replyCountLabel(ChatFeedModel.threadReplyCount(unanswered, root: 1)),
                   "0 Replies", "never '1 Reply' for an empty thread")
    // Root paged out (threadItems drops it): every loaded row IS a reply.
    XCTAssertEqual(ChatFeedModel.threadReplyCount(Array(thread.dropFirst()), root: 1), 2,
                   "unloaded root — the whole list is replies")
    XCTAssertEqual(ChatFeedModel.threadReplyCount([], root: 1), 0, "nothing loaded at all")
  }

  func testThreadItemsWithUnloadedRoot() {
    // Root scrolled out of the loaded window: the thread still folds from the
    // replies we can see (the view's list starts at the oldest loaded reply,
    // under its "the original message isn't available" note).
    let msgs = Array(threadItemsFixture().dropFirst(2))
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).map(\.id), [3, 4],
                   "unloaded root — replies only")
    XCTAssertEqual(ChatFeedModel.threadItems(in: threadItemsFixture(), root: 99).map(\.id), [],
                   "an unknown root has no thread")
  }

  func testThreadReplyRefSnapshotsLoadedRootAndFallsBack() {
    let msgs = threadItemsFixture()
    // Loaded root: a fresh snapshot of its name/text (what the composer stages
    // while the thread view is open).
    var raw = MessagePayload()
    raw.name = "Al"
    raw.text = "root"
    var withRaw = msgs
    withRaw[0].raw = raw
    let staged = ChatFeedModel.threadReplyRef(in: withRaw, root: 1)
    XCTAssertEqual(staged.id, 1)
    XCTAssertEqual(staged.name, "Al")
    XCTAssertEqual(staged.snippet, "root")

    // Unloaded root: the quoted snapshot a loaded thread member carries stands
    // in (the web's threadFallback via threadTarget).
    let partial = Array(msgs.dropFirst(2))
    let fallback = ChatFeedModel.threadReplyRef(in: partial, root: 1)
    XCTAssertEqual(fallback.id, 1)
    XCTAssertEqual(fallback.name, "Al")
    XCTAssertEqual(fallback.snippet, "root")

    // Nothing of the thread loaded at all: keep at least the root id, so the
    // staged reply still continues the thread.
    let bare = ChatFeedModel.threadReplyRef(in: [], root: 7)
    XCTAssertEqual(bare.id, 7)
  }

  func testHostileReplyPayloadsTerminate() {
    // Two flagged replies quoting each other: with membership read straight
    // off the flag there is no walk to cycle, but the rollup must still be
    // sane — each is in the OTHER's "thread", neither is its own root.
    var list = [
      Message(id: 1, name: "A", text: "a", mine: false, at: 1, edited: false,
              reply: ReplyRef(id: 2, name: "B", snippet: "b", thread: true)),
      Message(id: 2, name: "B", text: "b", mine: false, at: 2, edited: false,
              reply: ReplyRef(id: 1, name: "A", snippet: "a", thread: true)),
    ]
    ChatFeedModel.refreshReplyCounts(&list) // must not hang
    XCTAssertEqual(list[0].threadRootID, 2)
    XCTAssertEqual(list[1].threadRootID, 1)
    XCTAssertEqual(list.map(\.replyCount), [1, 1])
  }
}
