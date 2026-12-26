import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's People on the iPhone and Mac: what's read, what a change does to
// it, and what's sent. The server here is made up; internal/messenger's tests
// hold the real one to the same shapes.
@MainActor
final class AdminModelTests: XCTestCase {
    private let ik = ECIES.randomAESKey()
    private let mine = ECIES.generateUserKeypair()
    private let now: Int64 = 1_766_700_000

    override func setUp() async throws { AdminServer.reset() }

    private func model() -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: "https://admin-model.test", deviceToken: "t", screenName: "Aoife", userPub: mine.pub, userPriv: mine.priv, myUserId: "aoife")
        return AdminModel(store: ThreadStore(instance: instance),
                          api: LChatAPI(baseURL: URL(string: "https://admin-model.test")!, token: "t", session: URLSession(configuration: config)))
    }

    private func user(_ id: String, _ label: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "label": label, "label_blob": "", "joined": true, "joined_at": now, "created_at": now, "role": "member", "is_agent": false].merging(more) { $1 }
    }

    private func serve() throws {
        AdminServer.gets["/api/admin/users"] = ["users": [
            user("aoife", "Aoife", ["role": "admin"]),
            user("finn", "Finn", ["named_in": 2, "invited_by": "aoife", "public_key": "pub"]),
            user("dara", "Dara", ["invited_by": "gone", "joined_via": "Newsletter"]),
            user("isla", "Isla", ["joined": false, "joins_as_admin": true]),
            user("chef", "Chef", ["is_agent": true]),
        ]]
        let report = ["id": "r", "reported_id": "finn", "status": "open"]
        AdminServer.gets["/api/admin/reports"] = ["reports": [report, ["id": "r2", "reported_id": "left", "status": "open"], ["id": "r3", "reported_id": "dara", "status": "closed"]]]
        let intro = try ECIES.seal(bytes: Data(#"{"v":1,"name":"Grace","note":"Hi"}"#.utf8), recipientPubB64: mine.pub)
        AdminServer.gets["/api/admin/join-requests"] = ["requests": [["id": "q", "blob": intro]]]
        AdminServer.gets["/api/tiers"] = ["tiers": [["id": "s", "name": "Sopranos", "members": ["dara", "finn"]], ["id": "c", "name": "Committee", "members": ["finn"]]]]
    }

    func testReadsWhosHereAndWhatsWaiting() async throws {
        try serve()
        let m = model()
        await m.load()
        XCTAssertEqual(m.state, .ready)
        XCTAssertEqual(m.matching("").map(\.name), ["Aoife", "Dara", "Finn"], "me first, no bots, no unused invites")
        XCTAssertEqual(m.matching(" fI ").map(\.id), ["finn"])
        XCTAssertEqual(m.waiting.map(\.id), ["isla"])
        XCTAssertEqual(m.levels(of: "finn"), "Sopranos, Committee")
        XCTAssertEqual(m.reportsLine, "About Finn and A former member")
        XCTAssertEqual(m.askingLine, "Grace")
        XCTAssertEqual(AdminWords.cameBy(m.person("finn")!), "Invited by Aoife")
        XCTAssertEqual(AdminWords.cameBy(m.person("dara")!), "Newsletter link")
    }

    func testAReadThatFailsLeavesWhatsThere() async throws {
        let m = model()
        await m.load()
        XCTAssertEqual(m.state, .failed)
        try serve()
        await m.load()
        XCTAssertEqual(m.state, .ready)
        AdminServer.gets["/api/admin/reports"] = nil
        await m.load()
        XCTAssertEqual(m.state, .ready)
        XCTAssertEqual(m.people.count, 5)
    }

    func testNoLongerAnAdmin() async throws {
        try serve()
        let m = model()
        AdminServer.status["/api/admin/users"] = 401
        await m.load()
        XCTAssertEqual(m.state, .gone)
    }

    func testAChangeStaysWhenTheNextReadFails() async throws {
        try serve()
        let m = model()
        await m.load()
        AdminServer.gets = [:]
        let made = await m.setAdmin(m.person("finn")!, true)
        XCTAssertEqual(made, "")
        XCTAssertTrue(m.person("finn")!.isAdmin)
        let removed = await m.remove(m.person("finn")!, ban: true)
        XCTAssertEqual(removed, "")
        XCTAssertNil(m.person("finn"))
        XCTAssertEqual(AdminServer.sent("/api/admin/users/finn/role")?["role"] as? String, "admin")
        XCTAssertEqual(AdminServer.sent("/api/admin/users/finn/ban")?["member"] as? Bool, true)
    }

    func testWhatARefusalSays() async throws {
        try serve()
        let m = model()
        await m.load()
        let finn = m.person("finn")!, isla = m.person("isla")!
        for (why, words) in [("last admin", AdminWords.last), ("not joined", AdminWords.notJoinedYet), ("else", AdminWords.failed)] {
            AdminServer.refuse["/api/admin/users/finn/role"] = why
            let said = await m.setAdmin(finn, false)
            XCTAssertEqual(said, words)
        }
        AdminServer.status["/api/admin/users/finn/remove"] = 500
        let removed = await m.remove(finn, ban: false)
        XCTAssertEqual(removed, AdminWords.removeFailed)
        AdminServer.refuse["/api/admin/users/isla/remove"] = "already joined"
        let cancelled = await m.cancelInvite(isla)
        XCTAssertEqual(cancelled, AdminWords.cancelFailed)
        XCTAssertEqual(AdminServer.sent("/api/admin/users/isla/remove")?["member"] as? Bool, false, "never taken for removing a member")
        XCTAssertNotNil(m.person("isla"))
    }

    private func secret(in link: String?) throws -> String {
        let fragment = try XCTUnwrap(link?.components(separatedBy: "#e1.").last)
        return String(fragment.prefix { $0 != "~" })
    }

    func testANewLinkWithNoChatBehindIt() async throws {
        try serve()
        let m = model()
        await m.load()
        let link = await m.resend(m.person("isla")!)
        let secret = try secret(in: link)
        let made = try InviteCrypto.derive(secret)
        let sent = try XCTUnwrap(AdminServer.sent("/api/admin/key-invites"))
        XCTAssertEqual(sent["id"] as? String, made.id)
        XCTAssertEqual(sent["claim_hash"] as? String, made.claimHash)
        XCTAssertEqual(sent["user_id"] as? String, "isla")
        XCTAssertFalse("\(sent)".contains(secret), "the secret is only in the link")
    }

    func testAnInviteIntoSomeoneElsesChatCantBeSentFromHere() async throws {
        try serve()
        let m = model()
        AdminServer.gets["/api/admin/users"] = ["users": [user("isla", "Isla", ["joined": false, "pending_dm": true])]]
        await m.load()
        let isla = m.person("isla")!
        XCTAssertFalse(m.canResend(isla))
        m.store.threads = [ChatThread(id: "dm", kind: "dm", title: "Isla", preview: "", lastAt: 0, unread: false, pinned: false, hidden: false, members: ["aoife", "isla"], threadKeyB64: ECIES.randomAESKey().base64urlEncodedString())]
        XCTAssertTrue(m.canResend(isla))
        let link = await m.resend(isla)
        let secret = try secret(in: link)
        let sent = try XCTUnwrap(AdminServer.sent("/api/invites"))
        let sealed = try InviteCrypto.derive(secret).wrapKey.decryptJSON([String: String].self, blob: sent["wrapped"] as! String)
        XCTAssertEqual(sealed["threadKey"], m.store.threads[0].threadKeyB64)
        XCTAssertEqual(sealed["name"], "Isla")
        XCTAssertEqual(sent["thread_id"] as? String, "dm")
    }

    /// Whichever link they join with, it isn't taken for a swapped key.
    func testEitherOfTwoLinksProvesWhoJoined() throws {
        let keys = try (0..<3).map { _ in try InviteCrypto.derive(InviteCrypto.randomSecret()).bindKey }
        let both = InviteCrypto.bindKeys(InviteCrypto.bindKeys(nil, adding: keys[0]), adding: keys[1])
        for (i, key) in keys.enumerated() {
            let mac = try XCTUnwrap(InviteCrypto.bindMac(bindKeyB64: key, pubB64: mine.pub))
            XCTAssertEqual(InviteCrypto.verifyBindMac(anyOf: both, pubB64: mine.pub, macB64: mac), i < 2)
        }
        XCTAssertEqual(InviteCrypto.bindKeys(nil, adding: "a"), "a", "one link is kept as it always was")
        XCTAssertEqual(InviteCrypto.bindKeys("a,b", adding: "a"), "b,a", "no link twice")
        XCTAssertEqual((0..<12).reduce("") { InviteCrypto.bindKeys($0, adding: "\($1)") }, "2,3,4,5,6,7,8,9,10,11")
    }

    /// What the Mac's Settings lists: remembered, and kept when nothing answers.
    func testTheSpacesYouRun() async throws {
        let suite = "admin-spaces-test"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.removePersistentDomain(forName: suite)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let session = URLSession(configuration: config)
        let choir = SavedInstance(origin: "https://admin-model.test", deviceToken: "t", screenName: "Aoife", userPub: mine.pub, userPriv: mine.priv, myUserId: "aoife")

        let spaces = AdminSpaces(defaults: defaults, session: session)
        spaces.note(choir.id, waiting: 3)
        XCTAssertEqual(spaces.waiting, [:], "nothing to say about a space they don't run")
        try serve()
        AdminServer.gets["/api/me"] = ["role": "admin"]
        await spaces.look(at: [choir])
        XCTAssertEqual(spaces.waiting, [choir.id: 3], "2 open reports and 1 person asking")

        // A question wakes a space that's asleep, so not again so soon.
        let first = try XCTUnwrap(spaces.asked[choir.id]), asks = AdminServer.asks
        await spaces.look(at: [choir], now: first + AdminSpaces.every - 1)
        XCTAssertEqual(AdminServer.asks, asks)
        await spaces.look(at: [choir], now: first + AdminSpaces.every)
        XCTAssertGreaterThan(AdminServer.asks, asks)

        AdminServer.reset()
        let next = AdminSpaces(defaults: defaults, session: session)
        XCTAssertTrue(next.runs(choir.id), "remembered")
        await next.look(at: [choir])
        XCTAssertTrue(next.runs(choir.id), "a space that doesn't answer keeps its place")
        AdminServer.gets["/api/me"] = ["role": "admin"]
        next.note(choir.id, waiting: 2)
        next.asked = [:]
        await next.look(at: [choir])
        XCTAssertEqual(next.waiting, [choir.id: 2], "no count is not none")

        AdminServer.gets["/api/me"] = ["role": "member"]
        next.asked = [:]
        await next.look(at: [choir])
        XCTAssertFalse(next.runs(choir.id))
        XCTAssertFalse(AdminSpaces(defaults: defaults, session: session).runs(choir.id))
    }

    func testWords() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Dublin")!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        func ago(_ days: Int, _ hour: Int = 23) -> Int64 {
            Int64(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25 - days, hour: hour))!.timeIntervalSince1970)
        }
        XCTAssertEqual(AdminWords.invitedAgo(ago(0, 8), now: morning, calendar: calendar), "Invited today")
        XCTAssertEqual(AdminWords.invitedAgo(ago(1), now: morning, calendar: calendar), "Invited yesterday")
        XCTAssertEqual(AdminWords.invitedAgo(ago(3), now: morning, calendar: calendar), "Invited 3 days ago")
        var isla = AdminPerson(id: "isla")
        isla.createdAt = ago(1)
        isla.joinsAsAdmin = true
        XCTAssertEqual(AdminWords.waitingLine(isla, now: morning, calendar: calendar), "Invited yesterday. Hasn’t joined yet. They’ll be an admin when they join.")
        XCTAssertEqual(AdminWords.reports(1), "1 report")
        XCTAssertEqual(AdminWords.asking(2), "2 people asking to join")
        XCTAssertEqual(AdminWords.about([("a", "Finn"), ("a", "Finn")]), "About Finn")
        XCTAssertEqual(AdminWords.about([("a", "Finn"), ("b", "Finn"), ("c", "Dara")]), "About Finn and 2 others")
        // An alert's title and the line under it are the whole approved text.
        for q in [AdminWords.askRemove("Finn"), AdminWords.askBan("Finn"), AdminWords.askCancel] {
            XCTAssertEqual(q.heading + " " + q.detail, q.title)
            XCTAssertTrue(q.heading.hasSuffix("?"))
        }
        XCTAssertEqual(AdminWords.askMake("Dara").heading, "Make Dara an admin?")
        XCTAssertEqual(AdminWords.list(["Ben", "Chidi", "Dara"]), "Ben, Chidi and Dara")
    }
}

/// The space, as far as Admin can tell. Whatever isn't in `gets` fails.
private final class AdminServer: URLProtocol {
    nonisolated(unsafe) static var gets: [String: Any] = [:]
    nonisolated(unsafe) static var status: [String: Int] = [:]
    nonisolated(unsafe) static var refuse: [String: String] = [:]
    nonisolated(unsafe) static var posts: [(path: String, body: [String: Any])] = []
    nonisolated(unsafe) static var asks = 0
    static func reset() { (gets, status, refuse, posts, asks) = ([:], [:], [:], [], 0) }
    static func sent(_ path: String) -> [String: Any]? { posts.last { $0.path == path }?.body }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        var code = Self.status[path] ?? 200, reply: Any = ["ok": true]
        if request.httpMethod == "POST" {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(contentsOf: buffer[..<n]) }
                stream.close()
            }
            Self.posts.append((path, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]))
            if let why = Self.refuse[path] { (code, reply) = (409, ["error": why]) }
        } else {
            Self.asks += 1
            if let got = Self.gets[path] { reply = got } else if code == 200 { code = 500 }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
