import XCTest
@testable import LChatCore

// 🤖 Regression gates for NativeFeedModelCache's two cost fixes, counted
// rather than timed: the open chat's screen re-asking for its own model must
// not re-run the store catch-up (a store page read plus a main-thread pass
// over every loaded message), and warming the sidebar's top chats must never
// bump or evict a model the reader actually used.
//
// No sockets: the threads carry a non-empty but unusable key ("x"), so warm()
// still processes them while each model's start() bails before opening one.
// The cache is a process-wide singleton, so every test resets it on both
// sides (the DEBUG seams in NativeFeedModelCache.swift).
@MainActor
final class NativeFeedModelCacheGateTests: XCTestCase {
    #if DEBUG
    private let cache = NativeFeedModelCache.shared
    private let inst = SavedInstance(origin: "https://cache-gate.invalid", deviceToken: "tok",
                                     screenName: "Ada", userPub: "", userPriv: "")

    override func setUp() async throws {
        try await super.setUp()
        cache._testReset()
    }

    override func tearDown() async throws {
        cache._testReset()
        try await super.tearDown()
    }

    private func thread(_ id: String) -> ChatThread {
        ChatThread(id: id, kind: "dm", title: id, preview: "", lastAt: 0, unread: false,
                   pinned: false, hidden: false, members: [], threadKeyB64: "x")
    }

    private func open(_ id: String) -> ChatFeedModel {
        cache.model(for: inst, thread: thread(id), myUserId: "me")
    }

    // Each _testAge also clears the 2s throttle, so only the rule under test
    // can suppress a catch-up. Proven red: passing `catchUp: true` from
    // model(for:) (the pre-fix reuse) scheduled 1 on the re-ask.
    func testReAskingForTheOpenModelSkipsCatchUp() {
        let a = open("A")
        cache._testAge(instance: inst.id, thread: "A", lastUsed: Date())
        XCTAssertTrue(open("A") === a, "the parked model is reused")
        XCTAssertEqual(cache._testCatchUps, 0, "the open chat re-asking is not an arrival")

        // Control: arriving back from ANOTHER chat does catch up — the gate
        // above isn't passing because catch-ups never fire.
        _ = open("B")
        cache._testAge(instance: inst.id, thread: "A", lastUsed: Date())
        _ = open("A")
        XCTAssertEqual(cache._testCatchUps, 1, "a switch back catches up")
    }

    // Warming is not a hand-out: it must not make the open chat's next
    // re-ask look like an arrival from elsewhere. Proven red: warm() calling
    // model(for:) (the pre-fix body) moved lastServedKey to the warmed chat,
    // and the re-ask scheduled 1.
    func testWarmingDoesNotDisplaceTheOpenChat() {
        _ = open("A")
        cache.warm(instance: inst, threads: [thread("W1"), thread("W2")], myUserId: "me")
        XCTAssertTrue(cache._testIsParked(instance: inst.id, thread: "W1"), "warm filled a free slot")
        cache._testAge(instance: inst.id, thread: "A", lastUsed: Date())
        _ = open("A")
        XCTAssertEqual(cache._testCatchUps, 0)
    }

    // An already-parked model keeps its recency through a warm, and a freshly
    // warmed one sorts least recent. Proven red: the pre-fix warm (model(for:)
    // on every thread) re-stamped A's lastUsed to now.
    func testWarmLeavesRecencyAlone() {
        _ = open("A")
        let then = Date(timeIntervalSinceNow: -1_000)
        cache._testAge(instance: inst.id, thread: "A", lastUsed: then)
        cache.warm(instance: inst, threads: [thread("A"), thread("W")], myUserId: "me")
        XCTAssertEqual(cache._testLastUsed(instance: inst.id, thread: "A"), then,
                       "warming a parked model must not mark it used")
        XCTAssertEqual(cache._testLastUsed(instance: inst.id, thread: "W"), .distantPast,
                       "a warmed guess sorts behind everything actually opened")
    }

    // With every slot held by a model the reader opened, warming adds nothing
    // and evicts nothing. Proven red: the pre-fix warm created W1…W5 and
    // evicted one used model per warmed thread (U1…U5, least recent first).
    func testWarmNeverEvictsAUsedModel() {
        let used = (1...8).map { "U\($0)" }
        for (i, id) in used.enumerated() {
            _ = open(id)
            cache._testAge(instance: inst.id, thread: id,
                           lastUsed: Date(timeIntervalSinceNow: Double(i - 100)))
        }
        cache.warm(instance: inst, threads: (1...5).map { thread("W\($0)") }, myUserId: "me")
        for id in used {
            XCTAssertTrue(cache._testIsParked(instance: inst.id, thread: id), "\(id) was evicted by a warm")
        }
        XCTAssertFalse(cache._testIsParked(instance: inst.id, thread: "W1"), "no free slot to warm into")
    }
    #endif
}
