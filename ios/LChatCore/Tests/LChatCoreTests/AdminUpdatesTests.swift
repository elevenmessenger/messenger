import XCTest
@testable import LChatCore

// 🤖 Who writes "A new report is waiting." in Admin's chat, and when. The web's
// half is in test/admin-notes.browser.mjs.
@MainActor final class AdminUpdatesTests: XCTestCase {
    private let me = ECIES.generateUserKeypair()
    private let key = Data(repeating: 9, count: 32)
    private var store: ThreadStore!
    private var updates: AdminUpdates!

    override func setUp() async throws {
        AdminServer.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        updates = AdminUpdates(session: URLSession(configuration: config))
        updates.wait = .milliseconds(30)
        updates.inUse = { true }
        store = ThreadStore(instance: SavedInstance(origin: "https://updates-\(UUID().uuidString.lowercased()).test", deviceToken: "t", screenName: "Aoife", userPub: me.pub, userPriv: me.priv, myUserId: "aoife"))
        store.roster = [try person("admin")]
        store.threads = [ChatThread(id: "adm", kind: "self", title: "Admin", preview: "", lastAt: 5, unread: false, pinned: false, hidden: false, members: ["aoife"], threadKeyB64: key.base64urlEncodedString(), isApp: true, appId: "admin")]
        AdminServer.gets["/api/admin/join-requests"] = ["requests": [["id": "a"], ["id": "b"]]]
    }

    private func person(_ role: String) throws -> RosterEntry {
        try JSONDecoder().decode(RosterEntry.self, from: JSONSerialization.data(withJSONObject: ["user_id": "aoife", "label": "Aoife", "public_key": me.pub, "joined": true, "role": role] as [String: Any]))
    }
    private func hear(_ frame: [String: Any]) throws {
        updates.heard(try JSONDecoder().decode(ChatSocket.Frame.self, from: JSONSerialization.data(withJSONObject: frame)), in: store)
    }
    private func sealed(_ event: [String: Any]) throws -> String {
        try GroupKey(rawKey: key).encryptData(JSONSerialization.data(withJSONObject: event))
    }
    /// What has been written into the chat, oldest first.
    private func written() async throws -> [String] {
        await updates.settled(store)
        return try AdminServer.all("/api/messages").map { body in
            XCTAssertEqual(body["thread_id"] as? String, "adm")
            let e = try XCTUnwrap(JSONSerialization.jsonObject(with: GroupKey(rawKey: key).decryptData(blob: XCTUnwrap(body["blob"] as? String))) as? [String: Any])
            XCTAssertEqual(e["uid"] as? String, "aoife")
            return "\(e["type"] ?? "") \(e["n"] ?? "")"
        }
    }

    func testAReportAndPeopleAskingAreWrittenDownOnce() async throws {
        try hear(["type": "report_notice", "n": 3])
        try hear(["type": "join_requested"])
        try hear(["type": "join_requested"])
        let first = try await written()
        XCTAssertEqual(first, ["admin.report 3", "admin.ask 2"])
        // The next one starts afresh.
        try hear(["type": "report_notice", "n": 4])
        let next = try await written()
        XCTAssertEqual(next.last, "admin.report 4")
    }

    func testNotWhenABrowserHasDoneItAlready() async throws {
        try hear(["type": "report_notice", "n": 1])
        try hear(["type": "join_requested"])
        try hear(["type": "msg", "thread_id": "adm", "id": 8, "blob": sealed(["type": "admin.report", "n": 1])])
        try hear(["type": "msg", "thread_id": "other", "id": 9, "blob": sealed(["type": "admin.ask", "n": 1])])
        let all = try await written()
        XCTAssertEqual(all, ["admin.ask 2"], "only the one nobody had written")
    }

    func testNotTwiceWhileTheLastOneIsUnread() async throws {
        store.threads[0].unread = true
        AdminServer.gets["/api/messages"] = ["messages": [["id": 7, "created_at": 5, "blob": try sealed(["type": "admin.ask", "n": 1])]]]
        try hear(["type": "join_requested"])
        var all = try await written()
        XCTAssertEqual(all, [])
        // Something else there is unread: this is news.
        AdminServer.gets["/api/messages"] = ["messages": [["id": 8, "created_at": 5, "blob": try sealed(["type": "admin.note", "id": "x", "text": "Hi"])]]]
        try hear(["type": "join_requested"])
        all = try await written()
        XCTAssertEqual(all, ["admin.ask 2"])
    }

    func testOnlyByAnAdminWithTheAppInFront() async throws {
        updates.inUse = { false }
        try hear(["type": "report_notice", "n": 1])
        updates.inUse = { true }
        store.roster = [try person("member")]
        try hear(["type": "report_notice", "n": 1])
        store.roster = [try person("admin")]
        AdminServer.gets["/api/admin/join-requests"] = ["requests": [] as [Any]]
        try hear(["type": "join_requested"]) // dealt with before anyone could say so
        let all = try await written()
        XCTAssertEqual(all, [])
    }

    func testSeeingThePageReadsTheLine() async throws {
        store.threads[0].unread = true
        AdminServer.gets["/api/messages"] = ["messages": [["id": 7, "created_at": 5, "blob": try sealed(["type": "admin.report", "n": 1])]]]
        for place in [AdminPlace.home, .topic(.people), .asking] {
            await updates.saw(place, in: store)
            XCTAssertTrue(store.threads[0].unread, "\(place)")
        }
        await updates.saw(.topic(.reports), in: store)
        XCTAssertFalse(store.threads[0].unread)
    }

    func testTheirOwnLinesStillCountAsUnread() {
        XCTAssertTrue(AdminChatLine.isNews("admin.report") && AdminChatLine.isNews("admin.ask"))
        XCTAssertFalse(AdminChatLine.isNews("admin.note") || AdminChatLine.isNews("chat") || AdminChatLine.isNews(nil))
    }
}
