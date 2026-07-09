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
    ]
  }

  func testThreadGrouping() {
    var list = vectorMessages()
    ChatFeedModel.refreshReplyCounts(&list)

    // expected_threads.roots: every reply resolves to root 100.
    XCTAssertEqual(list.first { $0.id == 101 }?.threadRootID, 100)
    XCTAssertEqual(list.first { $0.id == 102 }?.threadRootID, 100, "legacy chain resolves transitively")
    XCTAssertEqual(list.first { $0.id == 103 }?.threadRootID, 100)
    XCTAssertNil(list.first { $0.id == 100 }?.threadRootID, "the root is not itself a reply")

    // expected_threads.reply_counts + first_reply.
    XCTAssertEqual(list.first { $0.id == 100 }?.replyCount, 3, "the root tallies its whole thread")
    XCTAssertEqual(list.first { $0.id == 100 }?.firstReplyID, 101)
    XCTAssertEqual(list.first { $0.id == 101 }?.replyCount, 0, "a mid-thread reply never tallies")
  }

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
