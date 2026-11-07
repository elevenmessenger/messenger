import XCTest
@testable import LChatCore

// 🤖 The feed change log (ChatFeedModel+FeedChanges.swift) through the real
// socket path: a fold that can prove what it did says so, and everything
// else is a reset — never a skip the container couldn't justify.
@MainActor
final class FeedChangeLogTests: XCTestCase {
    typealias M = ChatFeedModel.Message

    private var key: GroupKey!
    private var origin = ""

    override func tearDown() async throws {
        if !origin.isEmpty { await MessageStore.shared.clear(instance: origin) }
        try await super.tearDown()
    }

    #if DEBUG
    private func makeModel(rows n: Int = 50) throws -> ChatFeedModel {
        let raw = ECIES.randomAESKey()
        key = try GroupKey(rawKey: raw)
        origin = "https://changelog-\(UUID().uuidString).invalid"
        let inst = SavedInstance(origin: origin, deviceToken: "tok",
                                 screenName: "Ada", userPub: "", userPriv: "")
        let thread = ChatThread(id: "t1", kind: "dm", title: "Log", preview: "",
                                lastAt: 0, unread: false, pinned: false, hidden: false,
                                members: [], threadKeyB64: raw.base64urlEncodedString())
        let model = ChatFeedModel(instance: inst, thread: thread, myUserId: "me")
        model._testInject(messages: (1...n).map {
            M(id: Int64($0), name: "Bo", text: "m\($0)", mine: false, at: Int64($0), edited: false)
        })
        return model
    }

    private func frame(_ type: String, id: Int64, _ p: MessagePayload) throws -> ChatSocket.Frame {
        let obj: [String: Any] = ["type": type, "thread_id": "t1", "id": id, "created_at": id,
                                  "blob": try key.encryptJSON(p)]
        return try JSONDecoder().decode(ChatSocket.Frame.self,
                                        from: JSONSerialization.data(withJSONObject: obj))
    }

    private func chat(_ text: String, reply: ReplyRef? = nil) -> MessagePayload {
        var p = MessagePayload()
        p.name = "Bo"
        p.uid = "bo"
        p.text = text
        p.replyTo = reply
        return p
    }

    private func apply(_ model: ChatFeedModel, _ f: ChatSocket.Frame) async {
        model._testApply(f)
        await model._testSettle()
    }

    func testALiveMessageAtTheEndIsAnAppend() async throws {
        let model = try makeModel()
        let rev = model.feedRevision
        try await apply(model, frame("msg", id: 100, chat("hello")))
        try await apply(model, frame("msg", id: 101, chat("again")))
        XCTAssertEqual(model.feedChanges(since: rev), [.appended(1), .appended(1)])
        XCTAssertEqual(model.feedChanges(since: model.feedRevision), [], "nothing since now")
    }

    func testAnEditIsOneRowInPlace() async throws {
        let model = try makeModel()
        let rev = model.feedRevision
        try await apply(model, frame("edit", id: 30, chat("edited text")))
        XCTAssertEqual(model.feedChanges(since: rev), [.updated([30])])
    }

    func testAReactionIsOneRowInPlace() async throws {
        let model = try makeModel()
        let rev = model.feedRevision
        var r = MessagePayload()
        r.type = "reaction"
        r.uid = "bo"
        r.targetSid = 20
        r.emoji = "👍"
        r.on = true
        try await apply(model, frame("msg", id: 100, r))
        XCTAssertEqual(model.feedChanges(since: rev), [.updated([20])])
    }

    // A thread reply moves its root's tally (the full rollup runs) and never
    // joins the feed: the log can't vouch for a partial update, so it resets.
    func testAThreadReplyIsAReset() async throws {
        let model = try makeModel()
        let rev = model.feedRevision
        try await apply(model, frame("msg", id: 100, chat("in thread", reply: ReplyRef(id: 10, thread: true))))
        XCTAssertEqual(model.feedChanges(since: rev), [.reset])
    }

    // A message older than the newest (a late frame) lands mid-list.
    func testALateMessageMidListIsAReset() async throws {
        let model = try makeModel()
        model._testInject(messages: model.messages.filter { $0.id != 25 })
        let rev = model.feedRevision
        try await apply(model, frame("msg", id: 25, chat("late")))
        XCTAssertEqual(model.feedChanges(since: rev), [.reset])
    }

    func testWholesaleReplacementIsAReset() throws {
        let model = try makeModel()
        let rev = model.feedRevision
        model._testInject(messages: Array(model.messages.dropLast()))
        XCTAssertEqual(model.feedChanges(since: rev), [.reset])
    }

    // Further behind than the log reaches, or ahead of it: the log can't say.
    func testTheLogAnswersOnlyWhatItRemembers() async throws {
        let model = try makeModel()
        let rev = model.feedRevision
        for j in 0..<(ChatFeedModel.feedChangeLogDepth + 2) {
            try await apply(model, frame("msg", id: Int64(100 + j), chat("m")))
        }
        XCTAssertNil(model.feedChanges(since: rev), "fell off the end of the log")
        XCTAssertNil(model.feedChanges(since: model.feedRevision + 1), "a revision from the future")
        XCTAssertEqual(model.feedChanges(since: model.feedRevision - 1), [.appended(1)])
    }
    #endif
}
