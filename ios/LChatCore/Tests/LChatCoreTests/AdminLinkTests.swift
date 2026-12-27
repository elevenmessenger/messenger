import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's Invites and links on the iPhone and Mac: who's asking, what's sent
// when a link is changed, and what's shown when only half of it works. The server
// is made up (AdminServer.swift).
@MainActor
final class AdminLinkTests: XCTestCase {
    private let mine = ECIES.generateUserKeypair()
    private let path = "/api/admin/join-links"

    override func setUp() async throws { AdminServer.reset() }

    private func link(_ id: String, _ label: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "label": label, "created_by": "aoife", "created_at": 1, "joins": 0, "approval": "manual", "paused": false, "pending": 0].merging(more) { _, b in b }
    }

    private func model() async throws -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: "https://admin-model.test", deviceToken: "t", screenName: "Aoife", userPub: mine.pub, userPriv: mine.priv, myUserId: "aoife")
        let m = AdminModel(store: ThreadStore(instance: instance),
                           api: LChatAPI(baseURL: URL(string: "https://admin-model.test")!, token: "t", session: URLSession(configuration: config)))
        m.store.threads = [("a", "general", true), ("b", "races", true), ("c", "Committee", false)].map { id, title, first in
            var t = ChatThread(id: id, kind: "group", title: title, preview: "", lastAt: 0, unread: false, pinned: false, hidden: false, members: ["aoife"], threadKeyB64: "")
            t.defaultJoin = first
            return t
        }
        AdminServer.gets["/api/admin/users"] = ["users": [
            ["id": "aoife", "label": "Aoife", "label_blob": "", "joined": true, "role": "admin"],
            ["id": "ben", "label": "Ben", "label_blob": "", "joined": true, "role": "member", "joined_via": "Newsletter", "joined_at": Int(Date.now.timeIntervalSince1970)],
        ]]
        AdminServer.gets["/api/admin/reports"] = ["reports": [Any]()]
        AdminServer.gets["/api/tiers"] = ["tiers": NSNull()]
        func intro(_ json: String) throws -> String { try ECIES.seal(bytes: Data(json.utf8), recipientPubB64: mine.pub) }
        try AdminServer.gets["/api/admin/join-requests"] = ["requests": [
            ["id": "q1", "link_id": "n", "link_label": "Newsletter", "created_at": Int(Date.now.timeIntervalSince1970), "blob": intro(#"{"v":1,"name":"Grace","note":"I sang alto."}"#)] as [String: Any],
            ["id": "q2", "link_id": "x", "link_label": "", "created_at": 1_700_000_000, "blob": "not mine"],
        ]]
        AdminServer.gets[path] = ["links": [link("n", "Newsletter", ["joins": 3, "max_joins": 50]), link("gone", "Old", ["revoked_at": 9]), link("p", "Poster link", ["approval": "auto", "expires_at": 9])],
                                  "recent": [["user_id": "ben", "link_id": "n"], ["user_id": "left", "link_id": "n"]], "auto_blocked": ""]
        AdminServer.gets["/api/admin/settings"] = ["user_invites": true]
        await m.load()
        await m.loadLinks()
        XCTAssertEqual(m.state, .ready)
        return m
    }

    func testWhatsRead() async throws {
        let m = try await model(), got = try XCTUnwrap(m.links)
        XCTAssertEqual(got.links.map(\.id), ["n", "p"], "a deleted one isn't listed")
        XCTAssertTrue(got.members && got.canBeOpen)
        XCTAssertEqual(got.links.map { AdminLinkWords.line($0) }, ["You let each person in. 3 of 50 joins used", "Anyone with the link. No one has joined yet"])
        XCTAssertEqual(got.links.map { AdminLinkWords.state($0) }, ["", "Expired"])
        XCTAssertEqual(m.cameIn(by: got.links[0]).map(\.name), ["Ben"], "somebody who has left isn't")
        XCTAssertEqual(AdminLinkWords.joined(m.person("ben")!), "Newsletter link, today")
        XCTAssertNil(m.seatsNote)

        XCTAssertEqual(m.asks.map(\.who), ["Grace", "Someone"])
        XCTAssertEqual(m.asks.map(\.note), ["I sang alto.", ""])
        XCTAssertEqual(m.asks.map(\.locked), [false, true])
        XCTAssertEqual(AdminLinkWords.asked(m.asks[0]), "Newsletter link, today")
        XCTAssertTrue(AdminLinkWords.asked(m.asks[1]).hasPrefix("Via a join link, "))
        XCTAssertEqual(m.waitingCount, 2)
    }

    /// The app that opens a link is the check on the one that makes it.
    func testTheAddress() async throws {
        let m = try await model()
        let id = "abcdefghijklmnopqrstuv", b = String(repeating: "b", count: 22)
        m.links?.links[0].id = id
        var read = try XCTUnwrap(parseAskLink(m.url(of: m.links!.links[0])))
        XCTAssertEqual([read.origin, read.linkID, read.brandingKey], ["https://admin-model.test", id, ""])
        m.links?.brandingKey = b
        read = try XCTUnwrap(parseAskLink(m.url(of: m.links!.links[0])))
        XCTAssertEqual([read.linkID, read.brandingKey], [id, b])
    }

    func testLettingSomebodyIn() async throws {
        let m = try await model(), q = m.asks[0]
        AdminServer.status["/api/admin/join-requests/q1/approve"] = 500
        var said = await m.decide(q, letIn: true)
        XCTAssertEqual(said, AdminLinkWords.approveFailed)
        XCTAssertEqual(m.asks.count, 2)
        AdminServer.status = [:]
        AdminServer.gets = [:] // and nothing can be read after it
        said = await m.decide(q, letIn: true)
        XCTAssertEqual(said, "")
        XCTAssertEqual(m.asks.map(\.id), ["q2"])
        said = await m.decide(m.asks[0], letIn: false)
        XCTAssertEqual(AdminServer.posts.last?.path, "/api/admin/join-requests/q2/decline")
        XCTAssertTrue(m.asks.isEmpty)
    }

    /// Not the copy this device read when it opened: an admin may have started a new one since.
    func testTheyGetTheKeyAsItIsNow() async throws {
        let m = try await model(), grace = ECIES.generateUserKeypair(), now = ECIES.randomAESKey()
        AdminServer.replies["/api/admin/join-requests/q1/approve"] = ["user_id": "grace", "public_key": grace.pub]
        AdminServer.gets["/api/instance-key"] = try ["wrapped": ECIES.wrap(rawKey: now, recipientPubB64: mine.pub), "have": ["aoife"]] as [String: Any]
        let said = await m.decide(m.asks[0], letIn: true)
        XCTAssertEqual(said, "")
        let grant = try XCTUnwrap((AdminServer.sent("/api/instance-key")?["grants"] as? [[String: String]])?.first)
        XCTAssertEqual(grant["user_id"], "grace")
        XCTAssertEqual(try ECIES.unwrap(wrappedB64: grant["wrapped"]!, privPkcs8B64: grace.priv), now)
    }

    func testSomebodyElseAnsweredFirst() async throws {
        let m = try await model(), q = m.asks[0]
        AdminServer.refuse["/api/admin/join-requests/q1/approve"] = "already decided"
        AdminServer.gets["/api/admin/join-requests"] = ["requests": [Any]()]
        let said = await m.decide(q, letIn: true)
        XCTAssertEqual(said, "", "there's nothing to try again")
        XCTAssertTrue(m.asks.isEmpty)
    }

    func testChangingALink() async throws {
        let m = try await model(), n = m.links!.links[0], one = path + "/n"
        AdminServer.status[one] = 500
        var said = await m.change(n, .many(10))
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertEqual(m.link("n")?.max_joins, 50, "back as it was")
        AdminServer.refuse[one] = "no_bot"
        said = await m.change(n, .open(true))
        XCTAssertEqual(said, AdminLinkWords.noBot)
        XCTAssertEqual(m.link("n")?.isOpen, false)

        AdminServer.refuse = [:]
        AdminServer.status = [:]
        AdminServer.gets = [:] // what's changed stays changed, though nothing can be read
        for change in [AdminLinkChange.many(10), .stops(99), .paused(true), .open(true)] {
            said = await m.change(m.link("n")!, change)
            XCTAssertEqual(said, "")
        }
        let now = try XCTUnwrap(m.link("n"))
        XCTAssertEqual([now.max_joins, now.expires_at], [10, 99])
        XCTAssertTrue(now.paused && now.isOpen)
        XCTAssertEqual(AdminServer.all(one).suffix(4).map { $0.keys.sorted() }, [["max_joins"], ["expires_at"], ["paused"], ["approval"]], "one thing at a time")
    }

    func testAReadingFromBeforeAChangeDoesntCount() async throws {
        let m = try await model()
        AdminServer.gets["/api/admin/settings"] = ["user_invites": true]
        async let early: Void = m.loadLinks()
        let said = await m.setMembersInvite(false)
        await early
        XCTAssertEqual(said, AdminLinkWords.membersOff)
        XCTAssertEqual(AdminServer.sent("/api/admin/settings")?["user_invites"] as? Bool, false)
        AdminServer.gets = [:]
        AdminServer.status["/api/admin/settings"] = 500
        let was = m.links!.members, failed = await m.setMembersInvite(!was)
        XCTAssertEqual(failed, AdminWords.failed)
        XCTAssertEqual(m.links!.members, was)
    }

    func testANewAddressIsTheSamePage() async throws {
        let m = try await model()
        AdminServer.replies[path + "/n/rotate"] = ["ok": true, "id": "n2"]
        AdminServer.replies[path + "/n2/rotate"] = ["ok": true, "id": "n3"]
        AdminServer.gets = [:]
        var said = await m.newAddress(m.link("n")!)
        XCTAssertEqual(said, "")
        XCTAssertEqual(m.link("n")?.id, "n2")
        said = await m.newAddress(m.link("n")!)
        XCTAssertEqual(m.link("n")?.id, "n3")
        XCTAssertEqual(m.link("n2")?.id, "n3")
        XCTAssertEqual(m.link("n")?.label, "Newsletter")
        said = await m.delete(m.link("n")!)
        XCTAssertEqual(AdminServer.posts.last?.path, path + "/n3/revoke")
        XCTAssertNil(m.link("n"))
        AdminServer.replies = [:]
        said = await m.newAddress(m.link("p")!)
        XCTAssertEqual(said, AdminLinkWords.addressFailed, "with no new one to show")
    }

    func testMakingOne() async throws {
        let m = try await model()
        m.newLink = AdminNewLink(name: "  ", isOpen: true, many: 10, stops: 0)
        var made = await m.makeLink()
        XCTAssertEqual(made.problem, AdminLinkWords.needName)
        m.newLink.name = " Open day "
        AdminServer.status[path] = 500
        made = await m.makeLink()
        XCTAssertEqual(made.problem, AdminLinkWords.createFailed)
        XCTAssertEqual(m.newLink.name, " Open day ", "nothing's lost")
        AdminServer.status = [:]
        AdminServer.replies[path] = ["id": "new"]
        made = await m.makeLink()
        XCTAssertEqual(made.id, "new")
        XCTAssertEqual(m.newLink, AdminNewLink())
        let sent = try XCTUnwrap(AdminServer.sent(path))
        XCTAssertEqual([sent["label"], sent["approval"]] as? [String], ["Open day", "auto"])
        XCTAssertEqual([sent["max_joins"], sent["expires_at"]] as? [Int], [10, 0])
        // The bot went while it was being filled in.
        m.newLink = AdminNewLink(name: "Later", isOpen: true)
        m.links?.canBeOpen = false
        _ = await m.makeLink()
        XCTAssertEqual(AdminServer.sent(path)?["approval"] as? String, "manual")
        XCTAssertEqual(AdminModel.cut(String(repeating: "🎶", count: 90)).count, 80)
    }

    func testAnInviteForAnAdmin() async throws {
        let m = try await model()
        let link = await m.inviteAdmin()
        XCTAssertNotNil(link)
        let sent = try XCTUnwrap(AdminServer.sent("/api/admin/key-invites"))
        XCTAssertEqual(sent["grants_admin"] as? Bool, true)
        XCTAssertEqual(sent["user_id"] as? String, "")
        XCTAssertEqual(sent["wrapped"] as? String, "")
        XCTAssertFalse("\(sent)".contains(try XCTUnwrap(link?.split(separator: "#").last).split(separator: "~").first!), "the secret stays in the link")
    }

    func testSeats() async throws {
        let m = try await model()
        m.links?.seats = AdminLinks.Seats(paid: 1, used: 1)
        XCTAssertEqual(m.seatsNote, "All 1 paid seat is taken. People using an \"anyone with the link\" link now wait here for you to let them in.")
        m.links?.links.removeAll(where: \.isOpen)
        XCTAssertNil(m.seatsNote, "none of the links is one")
        XCTAssertEqual(AdminLinkWords.seatsLeft(20), "Your plan has 20 paid seats. Past that, this link asks an admin instead.")
    }

    func testChoicesAndTheQuestion() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Dublin")!
        XCTAssertEqual(AdminLinkWords.manyChoices(25).map(AdminLinkWords.upTo), ["Up to 10", "Up to 25", "Up to 50", "Up to 100", "No limit"])
        XCTAssertEqual(AdminLinkWords.manyChoices(50), [10, 50, 100, 0])
        // Saturday 24 October 2026, the night before the clocks go back.
        let today = calendar.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 22))!
        let ends = AdminLinkWords.stopsChoices(today: today, calendar: calendar)
        XCTAssertEqual(ends.count, 4)
        let first = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: TimeInterval(ends[0])))
        XCTAssertEqual([first.month, first.day, first.hour, first.minute, first.second], [10, 25, 23, 59, 59])
        XCTAssertEqual(AdminLinkWords.until(0), "Never")

        let m = try await model(), ask = AdminLinkWords.askOpen(m.firstGroups)
        XCTAssertEqual(ask.heading, "Anyone who finds this link can join.")
        XCTAssertEqual(ask.detail, "They'll be able to read #general and #races, including what was said before they arrived. You can remove anyone, and pause or delete the link at any time.")
        XCTAssertTrue(AdminLinkWords.askOpen([]).detail.hasPrefix("They won't be in any group until someone adds them. You can"))
        XCTAssertEqual(AdminLinkWords.askDelete("What? Now").heading, "Delete the “What? Now” link?")
    }
}
