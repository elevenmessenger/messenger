import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's Reports on the iPhone and Mac: what a report says, and what's sent
// when something is done about one, above all when only half of it works. The
// server is made up (AdminServer.swift).
@MainActor
final class AdminReportTests: XCTestCase {
    private let mine = ECIES.generateUserKeypair()
    private let dm = ECIES.randomAESKey()
    private let ts: Int64 = 1_766_700_000
    private let resolve = "/api/admin/reports/r/resolve"

    override func setUp() async throws {
        AdminServer.reset()
        AdminWarning.going = [:]
    }

    private func model() async throws -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: "https://admin-model.test", deviceToken: "t", screenName: "Aoife", userPub: mine.pub, userPriv: mine.priv, myUserId: "aoife")
        let m = AdminModel(store: ThreadStore(instance: instance),
                           api: LChatAPI(baseURL: URL(string: "https://admin-model.test")!, token: "t", session: URLSession(configuration: config)))
        func thread(_ id: String, _ kind: String, _ title: String, _ members: [String]) -> ChatThread {
            ChatThread(id: id, kind: kind, title: title, preview: "", lastAt: 0, unread: false, pinned: false, hidden: false, members: members, threadKeyB64: dm.base64urlEncodedString())
        }
        m.store.threads = [thread("dm", "dm", "Finn", ["aoife", "finn"]), thread("g", "group", "Rehearsals", ["aoife", "finn", "dara"])]
        let people = [("aoife", "Aoife", "admin"), ("finn", "Finn", "member"), ("dara", "Dara", "member")]
        AdminServer.gets["/api/admin/users"] = ["users": people.map { ["id": $0.0, "label": $0.1, "label_blob": "", "joined": true, "role": $0.2, "public_key": "pub"] }]
        let words = #"{"v":1,"category":"other","text":"Third time.","evidence":[{"name":"Finn","text":"","attachments":["a.jpg","b.jpg"]}]}"#
        try AdminServer.gets["/api/admin/reports"] = ["reports": [
            ["id": "r", "created_at": ts, "reporter_id": "dara", "reported_id": "finn", "thread_id": "g", "status": "open", "reporter_count": 1, "reported_count": 2, "invited_by": "left",
             "blob": ECIES.seal(bytes: Data(words.utf8), recipientPubB64: mine.pub)] as [String: Any],
            ["id": "old", "created_at": ts, "reporter_id": "left", "reported_id": "left", "status": "resolved", "action": "banned", "resolved_by": "aoife", "resolved_at": ts, "blob": "not mine"],
            ["id": "newer", "created_at": ts, "reporter_id": "dara", "reported_id": "finn", "status": "resolved", "action": "new thing", "resolved_by": "left", "resolved_at": ts + 9],
        ]]
        AdminServer.gets["/api/admin/join-requests"] = ["requests": [Any]()]
        AdminServer.gets["/api/tiers"] = ["tiers": [["id": "s", "name": "Sopranos", "members": ["finn"]], ["id": "c", "name": "Committee", "members": ["finn", "left"]]]]
        await m.load()
        XCTAssertEqual(m.state, .ready)
        return m
    }

    func testWhatAReportSays() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        XCTAssertEqual(m.open.map(\.id), ["r"])
        XCTAssertEqual(m.waitingCount, 1)
        XCTAssertEqual(m.title(r), "Finn: something else")
        XCTAssertEqual(r.content?.text, "Third time.")
        XCTAssertEqual(r.content?.evidence?.first?.attachments, ["a.jpg", "b.jpg"])
        XCTAssertTrue(m.fromLine(r).hasPrefix("From Dara, in Rehearsals. "))
        XCTAssertEqual(m.groupToLeave(r)?.id, "g")
        XCTAssertEqual(m.levelsHeld(by: "finn").map(\.name), ["Sopranos", "Committee"])
        XCTAssertTrue(m.levelsHeld(by: "left").isEmpty)

        XCTAssertEqual(m.closed.map(\.id), ["newer", "old"], "the last one closed is first")
        let old = try XCTUnwrap(m.report("old"))
        XCTAssertNil(old.content)
        XCTAssertEqual(m.title(old), "A former member")
        XCTAssertTrue(m.fromLine(old).hasPrefix("From a former member. "))
        XCTAssertEqual(m.closedLine(old), "Closed by Aoife. They were banned.")
        XCTAssertEqual(m.closedLine(m.closed[0]), "Closed by an admin.", "one this version doesn't know")
    }

    func testClosedStaysClosedWhenTheNextReadFails() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.gets = [:]
        let said = await m.closeWithNothing(r)
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "dismissed")
        XCTAssertEqual(m.closedLine(m.report("r")!), "Closed by Aoife. Nothing was needed.")
        XCTAssertEqual(m.waitingCount, 0)
    }

    func testWhatWasDoneIsWhatItsClosedAs() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.status[resolve] = 500
        var said = await m.removeLevel("s", r)
        XCTAssertEqual(said, AdminReportWords.failed)
        said = await m.removeLevel("s", r)
        XCTAssertEqual(AdminServer.all("/api/tiers/s/remove").count, 1, "not taken twice")
        said = await m.removeLevel("c", r)
        XCTAssertEqual(AdminServer.all("/api/tiers/c/remove").count, 1, "another one is another thing")
        XCTAssertEqual(AdminServer.sent("/api/tiers/c/remove")?["user_id"] as? String, "finn")
        AdminServer.status = [:]
        said = await m.closeWithNothing(r)
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "demoted")
    }

    func testOutOfTheGroupAndOutOfTheSpace() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.status["/api/threads/g/remove"] = 403
        var said = await m.removeFromGroup(r)
        XCTAssertEqual(said, AdminReportWords.failed)
        XCTAssertNil(AdminServer.sent(resolve), "nothing was done, so nothing's closed")
        AdminServer.status = [resolve: 500]
        said = await m.removeFromGroup(r)
        XCTAssertNil(m.groupToLeave(r), "done, though the report is still open")

        AdminServer.refuse["/api/admin/users/finn/remove"] = "last admin"
        said = await m.removePerson(r, ban: false)
        XCTAssertEqual(said, AdminWords.last)
        AdminServer.status = ["/api/admin/users/finn/ban": 500]
        said = await m.removePerson(r, ban: true)
        XCTAssertEqual(said, AdminReportWords.failed)
        AdminServer.status = [:]
        said = await m.removePerson(r, ban: true)
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "banned")
    }

    func testClosedByAnotherAdminFirst() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.refuse[resolve] = "already resolved"
        AdminServer.gets["/api/admin/reports"] = ["reports": [["id": "r", "reporter_id": "dara", "reported_id": "finn", "status": "resolved", "action": "warned", "resolved_by": "dara"]]]
        let said = await m.closeWithNothing(r)
        XCTAssertEqual(said, "")
        XCTAssertEqual(m.closedLine(m.report("r")!), "Closed by Dara. A warning was sent.")
        XCTAssertEqual(m.report("r")?.content?.text, "Third time.", "what was sent is still there")
    }

    // MARK: a warning goes once

    private var sent: [[String: Any]] { AdminServer.all("/api/messages") }

    func testAWarningIsAnOrdinaryMessageWithTheFlagInside() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        m.closing.drafts["r"] = "half"
        var said = await m.warn(r, " \n")
        XCTAssertEqual(said, AdminReportWords.failed)
        XCTAssertTrue(sent.isEmpty)
        said = await m.warn(r, " Please stop. ")
        XCTAssertEqual(said, "")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0]["thread_id"] as? String, "dm")
        let p = try GroupKey(base64url: dm.base64urlEncodedString()).decryptJSON(MessagePayload.self, blob: sent[0]["blob"] as! String)
        XCTAssertEqual([p.text, p.uid, p.name], ["Please stop.", "aoife", "Aoife"])
        XCTAssertEqual(p.warn, true)
        XCTAssertGreaterThan(p.ts ?? 0, 1_000_000_000_000, "in milliseconds")
        XCTAssertEqual(AdminServer.sent("/api/admin/warn")?["user_id"] as? String, "finn")
        XCTAssertEqual(AdminServer.sent("/api/admin/warn")?["report_id"] as? String, "r")
        XCTAssertFalse("\(AdminServer.posts.map(\.body))".contains("Please"), "the words only travel sealed")
        XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "warned")
        XCTAssertNil(m.closing.drafts["r"])
    }

    func testAWarningThatWentIsNeverSentAgain() async throws {
        for (first, words) in [("/api/admin/warn", "Stop."), (resolve, "Stop."), ("/api/admin/warn", "Other words.")] {
            AdminServer.reset()
            AdminWarning.going = [:]
            var m = try await model()
            let r = try XCTUnwrap(m.report("r"))
            AdminServer.status[first] = 500
            var said = await m.warn(r, "Stop.")
            XCTAssertEqual(said, AdminReportWords.failed)
            XCTAssertEqual(sent.count, 1)
            m = try await model() // another space was opened, and this one again
            AdminServer.status = [:]
            said = await m.warn(r, words)
            XCTAssertEqual(said, "")
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "warned")
        }
    }

    func testAWarningThatWasRefusedCanBeSent() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.status["/api/messages"] = 403
        var said = await m.warn(r, "Stop.")
        XCTAssertEqual(said, AdminReportWords.failed)
        XCTAssertNil(AdminServer.sent("/api/admin/warn"))
        AdminServer.status = [:]
        said = await m.warn(r, "Stop.")
        XCTAssertEqual(said, "")
        XCTAssertEqual(sent.count, 2, "asked twice, taken once")
    }

    func testAWarningWithNoAnswerIsLookedFor() async throws {
        for there in [true, false] {
            AdminServer.reset()
            AdminWarning.going = [:]
            let m = try await model(), r = try XCTUnwrap(m.report("r"))
            AdminServer.silent = ["/api/messages"]
            _ = await m.warn(r, "Stop.")
            AdminServer.silent = []
            var said = await m.warn(r, "Stop.") // the chat can't be read
            XCTAssertEqual(said, AdminReportWords.failed)
            XCTAssertEqual(sent.count, 1, "nobody can say, so nothing's sent")
            AdminServer.gets["/api/messages"] = ["messages": [["blob": "another"], ["blob": there ? sent[0]["blob"]! : "one more"]]]
            said = await m.warn(r, "Stop.")
            XCTAssertEqual(said, "")
            XCTAssertEqual(sent.count, there ? 1 : 2)
        }
    }

    func testClosedAnotherWayAfterAWarningThatWent() async throws {
        let m = try await model(), r = try XCTUnwrap(m.report("r"))
        AdminServer.status["/api/admin/warn"] = 500
        _ = await m.warn(r, "Stop.")
        AdminServer.status = [:]
        let said = await m.closeWithNothing(r)
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent(resolve)?["action"] as? String, "warned")
        XCTAssertEqual(AdminServer.all("/api/admin/warn").count, 2, "tried again")
        XCTAssertEqual(sent.count, 1)
    }

    // MARK: what admins have done

    func testWhatAdminsHaveDone() async throws {
        let m = try await model()
        AdminServer.gets["/api/admin/audit"] = ["entries": [
            ["id": 9, "ts": ts, "actor_id": "aoife", "action": "report.resolved", "detail": "dismissed"],
            ["id": 8, "ts": ts, "actor_id": "console", "action": "member.warned", "subject_id": "finn"],
            ["id": 7, "ts": ts, "actor_id": "left", "action": "member.banned", "subject_id": "gone"],
            ["id": 6, "ts": ts, "actor_id": "dara", "action": "admin.removed", "subject_id": "dara"],
            ["id": 5, "ts": ts, "actor_id": "dara", "action": "thread.removed"],
            ["id": 4, "ts": ts, "actor_id": "dara", "action": "some.thing"],
            ["id": 3, "ts": ts, "actor_id": "dara", "action": "joinlink.approval.auto"],
            ["id": 2, "ts": ts, "actor_id": "dara", "action": "joinlink.approval.manual"],
            ["id": 1, "ts": ts, "actor_id": "dara", "action": "join.auto", "subject_id": "finn"],
            ["id": 0, "ts": ts, "actor_id": "dara", "action": "join.auto"],
        ]]
        let entries = await m.audit(before: 0)
        XCTAssertEqual(entries?.map(m.deedLine), [
            "Aoife closed a report. Nothing was needed.", "Admin console warned Finn", "A former admin banned a former member",
            "Dara stopped being an admin", "Dara removed a member from a group", "Dara some.thing",
            "Dara set a join link to let anyone in", "Dara set a join link so an admin lets each person in",
            "Finn came in from a join link", "A member came in from a join link",
        ])
        AdminServer.gets["/api/admin/audit"] = nil
        let none = await m.audit(before: 4)
        XCTAssertNil(none, "no answer isn't an empty list")
    }

    func testDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Dublin")!
        calendar.locale = Locale(identifier: "en_IE")
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        func day(_ back: Int) -> String {
            AdminReportWords.day(Int64(calendar.date(byAdding: .day, value: -back, to: now)!.timeIntervalSince1970), now: now, calendar: calendar)
        }
        XCTAssertEqual([day(0), day(1)], ["today", "yesterday"])
        XCTAssertTrue(day(10).contains("15"))
        XCTAssertFalse(day(10).contains("2026"))
        XCTAssertTrue(day(400).contains("2025"))
        XCTAssertTrue(AdminReportWords.time(Int64(now.timeIntervalSince1970), now: now, calendar: calendar).hasPrefix("Today, "))
        XCTAssertEqual(AdminReportWords.openTab(0), "Open")
        XCTAssertEqual(AdminReportWords.openTab(1200), "Open, \(1200.formatted())")
    }
}
