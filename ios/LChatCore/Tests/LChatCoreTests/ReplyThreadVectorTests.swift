import XCTest
@testable import LChatCore

// 🤖 Cross-platform contract tests for reply-thread grouping — the native side
// of test/event-vectors/chat.json's `reply_thread_grouping` +
// `reply_in_thread_targets_root` vectors (web twin: test/event-vectors.test.mjs
// against chat.js's viewItems/replyTarget).
//
// The contract: reply threads group on the resolved ROOT message. New replies
// point straight at the root; a legacy chain (a reply quoting another reply)
// resolves transitively through loaded messages. Replying to ANY message in a
// thread stages the root — never the tapped reply.
final class ReplyThreadVectorTests: XCTestCase {
  typealias Message = ChatFeedModel.Message

  // The reply_thread_grouping vector's message_sequence, folded.
  private func vectorMessages() -> [Message] {
    let alice = MessagePayload(type: nil, uid: "user-alice-1", name: "Alice",
                               text: "Hello everyone", ts: 1_700_000_000_000,
                               action: nil, attachments: nil, replyTo: nil)
    return [
      Message(id: 100, name: "Alice", text: "Hello everyone", mine: false,
              at: 1_700_000_000, edited: false, raw: alice),
      Message(id: 101, name: "Bob", text: "Hi Alice", mine: false,
              at: 1_700_000_001, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone")),
      // Legacy chain: quotes reply 101, not the root — must still resolve to 100.
      Message(id: 102, name: "Charlie", text: "Welcome!", mine: false,
              at: 1_700_000_002, edited: false,
              reply: ReplyRef(id: 101, name: "Bob", snippet: "Hi Alice")),
      Message(id: 103, name: "Dana", text: "Good to be here", mine: false,
              at: 1_700_000_003, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone")),
      // Sent IN the thread (replyTo.thread): tallies like any reply, but the
      // main feed leaves it out — see testMainFeedVisibilityFromVector.
      Message(id: 104, name: "Erin", text: "Replying from inside the thread", mine: false,
              at: 1_700_000_004, edited: false,
              reply: ReplyRef(id: 100, name: "Alice", snippet: "Hello everyone", thread: true)),
    ]
  }

  func testThreadGrouping() {
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)

    // expected_threads.roots: every reply resolves to root 100.
    XCTAssertEqual(list.first { $0.id == 101 }?.threadRootID, 100)
    XCTAssertEqual(list.first { $0.id == 102 }?.threadRootID, 100, "legacy chain resolves transitively")
    XCTAssertEqual(list.first { $0.id == 103 }?.threadRootID, 100)
    XCTAssertEqual(list.first { $0.id == 104 }?.threadRootID, 100, "a thread-only reply groups like any other")
    XCTAssertNil(list.first { $0.id == 100 }?.threadRootID, "the root is not itself a reply")

    // expected_threads.reply_counts + first_reply.
    XCTAssertEqual(list.first { $0.id == 100 }?.replyCount, 4, "the root tallies its whole thread, thread-only replies included")
    XCTAssertEqual(list.first { $0.id == 100 }?.firstReplyID, 101)
    XCTAssertEqual(list.first { $0.id == 101 }?.replyCount, 0, "a mid-thread reply never tallies")
  }

  // ---- the quote card's thread link (web twin: chat.js threadLinkCount) ----
  // A reply that renders INLINE in the feed (a quote reply, and all the history
  // from before thread-only replies existed) has always opened its whole thread
  // on tap; its card now says so — but only when the thread holds more than
  // that one reply, and always with the SAME number the root's tally shows.

  func testQuoteCardThreadLinkIsTheRootsOwnTally() {
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)
    let root = list.first { $0.id == 100 }!
    for id: Int64 in [101, 102, 103, 104] {
      let m = list.first { $0.id == id }!
      XCTAssertEqual(m.threadReplyCount, root.replyCount,
                     "reply \(id) reads its root's tally — legacy chains and thread-only replies included")
      XCTAssertEqual(ChatFeedModel.threadLinkCount(m), 4, "…so its card links into the thread")
    }
    XCTAssertEqual(ChatFeedModel.threadLinkCount(root), 0,
                   "a root never wears one — it has the tally itself")
    XCTAssertEqual(ChatFeedModel.threadLinkCount(Message(id: 1, name: "Al", text: "hi", mine: false,
                                                         at: 1, edited: false)), 0,
                   "and a plain message has no thread to link to")
  }

  func testLoneQuoteReplyKeepsAPlainCardUntilASecondReplyLands() {
    let root = Message(id: 200, name: "Alice", text: "root", mine: false, at: 100, edited: false)
    let quote = Message(id: 201, name: "Bob", text: "quote reply", mine: false, at: 101, edited: false,
                        reply: ReplyRef(id: 200, name: "Alice", snippet: "root"))
    var list = [root, quote]
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(list[1].threadReplyCount, 1, "the thread holds exactly this one reply")
    XCTAssertEqual(ChatFeedModel.threadLinkCount(list[1]), 0,
                   "one reply is not a conversation to go and see — the card stays a plain quote")

    // A second reply lands in the thread (hidden from the transcript): there is
    // something through the card now, so it becomes a thread link.
    list.append(Message(id: 202, name: "Cy", text: "in thread", mine: false, at: 102, edited: false,
                        reply: ReplyRef(id: 200, name: "Alice", snippet: "root", thread: true)))
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(ChatFeedModel.threadLinkCount(list[1]), 2)
    XCTAssertEqual(list[0].replyCount, 2, "the same number the root's own tally shows")
  }

  func testReplyCountLabelPluralisesAndLocalises() {
    XCTAssertEqual(ChatFeedModel.replyCountLabel(1), "1 Reply", "never '1 Replies'")
    XCTAssertEqual(ChatFeedModel.replyCountLabel(2), "2 Replies")
    XCTAssertEqual(ChatFeedModel.replyCountLabel(1204), "\(1204.formatted(.number)) Replies",
                   "digits are locale-grouped")
  }

  // ---- thread-only replies vs the main feed (expected_main_feed) ------------
  // Driven straight from test/event-vectors/chat.json so the Swift side runs
  // the SAME sequence the web suite runs. Strict: expected_main_feed must be
  // present and name every message in the sequence — the keys are the
  // contract, a lagging JSON fails here rather than skipping.

  func testMainFeedVisibilityFromVector() throws {
    let v = try ChatVectors.vector("reply_thread_grouping")
    let sequence = try XCTUnwrap(v["message_sequence"] as? [[String: Any]])
    var list = try sequence.map(ChatVectors.message)
    ChatFeedModel.refreshReplyCounts(&list)

    // expected_threads, from the JSON this time (the hand-built twin above
    // pins the same numbers): roots, tallies, first reply.
    let threads = try XCTUnwrap(v["expected_threads"] as? [String: Any])
    let roots = try XCTUnwrap(threads["roots"] as? [String: NSNumber])
    for (sid, root) in roots {
      XCTAssertEqual(list.first { $0.id == Int64(sid) }?.threadRootID, root.int64Value, "root of \(sid)")
    }
    let counts = try XCTUnwrap(threads["reply_counts"] as? [String: NSNumber])
    for (sid, n) in counts {
      XCTAssertEqual(list.first { $0.id == Int64(sid) }?.replyCount, n.intValue, "reply count of \(sid)")
    }
    let first = try XCTUnwrap(threads["first_reply"] as? [String: NSNumber])
    for (sid, id) in first {
      XCTAssertEqual(list.first { $0.id == Int64(sid) }?.firstReplyID, id.int64Value, "first reply of \(sid)")
    }

    // expected_main_feed: every message's main-feed visibility, through the
    // pure filter — thread-only replies hidden, everything else (roots,
    // inline replies, legacy chains) shown, in order.
    let feed = try XCTUnwrap(v["expected_main_feed"] as? [String: Bool],
                             "reply_thread_grouping must carry expected_main_feed")
    let visible = ChatFeedModel.mainFeedItems(list)
    for m in list {
      let want = try XCTUnwrap(feed[String(m.id)], "expected_main_feed must name message \(m.id)")
      XCTAssertEqual(visible.contains { $0.id == m.id }, want, "main-feed visibility of \(m.id)")
    }
    XCTAssertEqual(visible.map(\.id), list.filter { feed[String($0.id)] == true }.map(\.id),
                   "the feed keeps server order")

    // The thread view still shows the whole thread, hidden replies included.
    let hidden = list.filter { feed[String($0.id)] == false }.map(\.id)
    XCTAssertFalse(hidden.isEmpty, "the vector must carry at least one thread-only reply")
    let thread = ChatFeedModel.threadItems(in: list, root: 100).map(\.id)
    for id in hidden {
      XCTAssertTrue(thread.contains(id), "thread-only reply \(id) folds into its thread")
    }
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
    // A legacy chain resolves to its root through a loaded mid-chain parent:
    // a flagged reply quoting a REPLY hides only when the resolved root is
    // loaded, not merely the quoted parent.
    let chained = Message(id: 5, name: "Di", text: "chain", mine: false, at: 5, edited: false,
                          reply: ReplyRef(id: 4, name: "Cy", snippet: "quote reply", thread: true))
    XCTAssertEqual(ChatFeedModel.mainFeedItems([a, inline, chained]).map(\.id), [1, 4],
                   "resolved root 1 loaded — hidden")
    XCTAssertEqual(ChatFeedModel.mainFeedItems([inline, chained]).map(\.id), [4, 5],
                   "quoted parent loaded but the resolved root 1 is not — shown")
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
    XCTAssertEqual(model.feedMessages.first { $0.id == 100 }?.replyCount, 4,
                   "the root's tally still counts the hidden reply")
  }
  #endif

  func testReplyTargetStagesRoot() {
    let list = vectorMessages()

    // expected_reply_target: replying to the legacy chain reply 102 stages the
    // root's id with a fresh snapshot of the root's name/text.
    let target = ChatFeedModel.replyTarget(in: list, for: list.first { $0.id == 102 }!)
    XCTAssertEqual(target.id, 100)
    XCTAssertEqual(target.name, "Alice")
    XCTAssertEqual(target.snippet, "Hello everyone")

    // Replying to a direct reply also stages the root.
    let fromDirect = ChatFeedModel.replyTarget(in: list, for: list.first { $0.id == 103 }!)
    XCTAssertEqual(fromDirect.id, 100)

    // Replying to a non-reply targets that message itself (it becomes the root).
    let fresh = ChatFeedModel.replyTarget(in: list, for: list.first { $0.id == 100 }!)
    XCTAssertEqual(fresh.id, 100)
    XCTAssertEqual(fresh.name, "Alice")
    XCTAssertEqual(fresh.snippet, "Hello everyone")
  }

  func testUnloadedRootFallsBackToQuotedRef() {
    // The parent scrolled out of the loaded window: keep the deepest pointer we
    // can see (the quoted ref's frozen snapshot) rather than inventing one.
    let orphan = Message(id: 200, name: "Eve", text: "Late reply", mine: false,
                         at: 1_700_000_010, edited: false,
                         reply: ReplyRef(id: 42, name: "Old Root", snippet: "long ago"))
    var list = [orphan]
    ChatFeedModel.refreshReplyCounts(&list)
    XCTAssertEqual(list[0].threadRootID, 42, "an unloaded parent is still the best-known root")

    let target = ChatFeedModel.replyTarget(in: list, for: list[0])
    XCTAssertEqual(target.id, 42)
    XCTAssertEqual(target.name, "Old Root")
    XCTAssertEqual(target.snippet, "long ago")
  }

  // threadItems — the thread view's selector; web twin: test/apps.test.mjs
  // "threadItems selects a root's whole thread — legacy chains resolve into it".
  private func threadItemsFixture() -> [Message] {
    [
      Message(id: 1, name: "Al", text: "root", mine: false, at: 1, edited: false),
      Message(id: 2, name: "Bo", text: "aside", mine: false, at: 2, edited: false),
      Message(id: 3, name: "Cy", text: "re", mine: false, at: 3, edited: false,
              reply: ReplyRef(id: 1, name: "Al", snippet: "root")),
      // A legacy chain: this reply quotes the REPLY (3), not the root — it
      // must still resolve transitively into 1's thread.
      Message(id: 4, name: "Al", text: "re-re", mine: false, at: 4, edited: false,
              reply: ReplyRef(id: 3, name: "Cy", snippet: "re")),
      Message(id: 5, name: "Bo", text: "other thread", mine: false, at: 5, edited: false,
              reply: ReplyRef(id: 2, name: "Bo", snippet: "aside")),
    ]
  }

  func testThreadItemsSelectsWholeThread() {
    let msgs = threadItemsFixture()
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).map(\.id), [1, 3, 4],
                   "root first, then its thread in server order; the reply-to-a-reply resolves in; asides and other threads stay out")
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 2).map(\.id), [2, 5],
                   "the other thread folds on its own root")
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

  func testThreadItemsWithUnloadedRoot() {
    // Root scrolled out of the loaded window: the thread still folds from the
    // replies we can see (the view renders the quoted snapshot as its header).
    let msgs = Array(threadItemsFixture().dropFirst(2))
    XCTAssertEqual(ChatFeedModel.threadItems(in: msgs, root: 1).map(\.id), [3, 4],
                   "unloaded root — replies only, chain intact")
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

    // Unloaded root: the deepest quoted ref a loaded thread member carries
    // stands in (the web's threadFallback via replyTarget).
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

  func testReplyCycleIsHopCapped() {
    // A hostile payload could quote in a cycle — the walk must terminate.
    var list = [
      Message(id: 1, name: "A", text: "a", mine: false, at: 1, edited: false,
              reply: ReplyRef(id: 2, name: "B", snippet: "b")),
      Message(id: 2, name: "B", text: "b", mine: false, at: 2, edited: false,
              reply: ReplyRef(id: 1, name: "A", snippet: "a")),
    ]
    ChatFeedModel.refreshReplyCounts(&list) // must not hang
    XCTAssertNotNil(list[0].threadRootID)
  }
}
