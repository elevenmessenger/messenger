import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's Access levels on the iPhone and Mac: who's put in one, who its key is
// made for, and what's never sent. The server is made up (AdminServer.swift), and
// does what internal/messenger does with a level's key: one is made, once.
@MainActor
final class AdminLevelTests: XCTestCase {
    private let me = ECIES.generateUserKeypair(), ben = ECIES.generateUserKeypair(), dara = ECIES.generateUserKeypair()
    private let origin = "https://admin-levels.test"
    nonisolated(unsafe) private var level: [String: Any] = [:]
    nonisolated(unsafe) private var minted = false

    override func setUp() async throws {
        AdminServer.reset()
        Keychain.testItems = [:]
        minted = false
        level = ["id": "gold", "name": "Gold", "members": [String](), "have": [String]()]
        AdminServer.gets = [
            "/api/admin/users": ["users": [
                ["id": "aoife", "label": "Aoife", "joined": true, "role": "admin", "public_key": me.pub],
                ["id": "ben", "label": "Ben", "joined": true, "public_key": ben.pub],
                ["id": "dara", "label": "Dara", "joined": true, "public_key": dara.pub],
                ["id": "quiet", "label": "Quiet", "joined": true],
            ]],
            "/api/admin/reports": ["reports": [Any]()],
            "/api/admin/join-requests": ["requests": [Any]()],
            "/api/admin/billing": ["platform": true, "available": true, "account": true, "account_id": "acct_1"] as [String: Any],
        ]
        AdminServer.does = { [unowned self] path, body, _, _ in self.change(path, body) }
        show()
    }
    override func tearDown() async throws { Keychain.testItems = nil; AdminServer.reset() }

    nonisolated private func show() { AdminServer.gets["/api/tiers"] = ["tiers": level.isEmpty ? [Any]() : [level]] }

    nonisolated private func change(_ path: String, _ body: [String: Any]) -> Int? {
        defer { show() }
        var members = level["members"] as? [String] ?? [], have = level["have"] as? [String] ?? []
        let who = body["user_id"] as? String ?? ""
        switch path {
        case "/api/tiers/gold/members": members = Array(Set(members + [who])).sorted()
        case "/api/tiers/gold/remove":
            members.removeAll { $0 == who }
            have.removeAll { $0 == who }
            if who == "aoife" { level["wrapped"] = nil }
            level["key_lost"] = minted && have.isEmpty
        case "/api/tiers/gold/keys":
            if minted && !have.contains("aoife") { return 403 }
            minted = true
            for g in body["grants"] as? [[String: String]] ?? [] {
                have = Array(Set(have + [g["user_id"]!])).sorted()
                if g["user_id"] == "aoife" { level["wrapped"] = g["wrapped"] }
            }
        case "/api/tiers/gold/price": level.merge(["price_cents": body["cents"]!, "currency": body["currency"] ?? "", "interval": body["interval"] ?? ""]) { _, new in new }
        case "/api/tiers/gold/policy": level["visibility"] = body["policy"]
        case "DELETE /api/tiers/gold": level = [:]; return nil
        default: return nil
        }
        (level["members"], level["have"]) = (members, have)
        return nil
    }

    private func model() async -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: origin, deviceToken: "t", screenName: "Aoife", userPub: me.pub, userPriv: me.priv, myUserId: "aoife")
        let m = AdminModel(store: ThreadStore(instance: instance), api: LChatAPI(baseURL: URL(string: origin)!, token: "t", session: URLSession(configuration: config)))
        await m.load()
        await m.loadLevels()
        return m
    }
    private func gold(_ m: AdminModel) throws -> TierRow { try XCTUnwrap(m.level("gold")) }
    private func who(_ m: AdminModel, _ id: String) throws -> AdminPerson { try XCTUnwrap(m.person(id)) }
    private var grants: [[[String: String]]] { AdminServer.all("/api/tiers/gold/keys").map { $0["grants"] as? [[String: String]] ?? [] } }

    // MARK: the key

    func testTheFirstPersonInALevelGetsItsKeyAndTheAdminDoesntKeepIt() async throws {
        let m = await model()
        let said = await m.put(try who(m, "ben"), in: try gold(m), true)
        XCTAssertEqual(said, "")
        XCTAssertEqual(grants.count, 1)
        XCTAssertEqual(grants[0].map { $0["user_id"] }, ["ben"])
        XCTAssertEqual(try ECIES.unwrap(wrappedB64: XCTUnwrap(grants[0][0]["wrapped"]), privPkcs8B64: ben.priv).count, 32)
        XCTAssertNil(try gold(m).wrapped, "looking after a level isn't a way to read it")
        // The next can only be given it by Ben.
        _ = await m.put(try who(m, "dara"), in: try gold(m), true)
        XCTAssertEqual(grants.count, 1, "never a second key")
        XCTAssertEqual(m.late(try gold(m)), ["dara"])
    }

    func testAnAdminInTheLevelHandsOnTheSameKey() async throws {
        let m = await model()
        _ = await m.put(try who(m, "aoife"), in: try gold(m), true)
        let mine = try ECIES.unwrap(wrappedB64: XCTUnwrap(try gold(m).wrapped), privPkcs8B64: me.priv)
        _ = await m.put(try who(m, "dara"), in: try gold(m), true)
        XCTAssertEqual(grants.last?.map { $0["user_id"] }, ["dara"])
        XCTAssertEqual(try ECIES.unwrap(wrappedB64: XCTUnwrap(grants.last?.first?["wrapped"]), privPkcs8B64: dara.priv), mine)
    }

    func testSeveralAtOnceMakeOneKey() async throws {
        let m = await model()
        let l = try gold(m), b = try who(m, "ben"), a = try who(m, "aoife"), d = try who(m, "dara")
        async let one = m.put(a, in: l, true)
        async let two = m.put(b, in: l, true)
        async let three = m.put(d, in: l, true)
        let all = await [one, two, three]
        XCTAssertEqual(all, ["", "", ""])
        XCTAssertEqual(Set(try gold(m).members ?? []), ["aoife", "ben", "dara"])
        let after = AdminServer.posts.map(\.path).filter { $0.hasPrefix("/api/tiers/gold/") }
        XCTAssertEqual(after.first, "/api/tiers/gold/members")
        XCTAssertEqual(after.dropFirst().first, "/api/tiers/gold/keys", "one is finished before the next")
    }

    func testAKeyNobodyCanBeGivenIsntMade() async throws {
        let m = await model()
        let said = await m.put(try who(m, "quiet"), in: try gold(m), true)
        XCTAssertEqual(said, "")
        XCTAssertTrue(grants.isEmpty)
        XCTAssertFalse(minted)
    }

    func testARefusalIsDrawnBack() async throws {
        let m = await model()
        AdminServer.status["/api/tiers/gold/members"] = 500
        let p = try who(m, "ben")
        let said = await m.put(p, in: try gold(m), true)
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertFalse(m.isIn(p, try gold(m)))
        XCTAssertTrue(grants.isEmpty)
    }

    // MARK: the level itself

    func testMakingAndDeletingALevel() async throws {
        let m = await model()
        let nameless = await m.makeLevel()
        XCTAssertEqual(nameless.problem, AdminLevelWords.needName)
        m.levelState.newName = " Founders "
        AdminServer.replies["/api/tiers"] = ["id": "f1"]
        let made = await m.makeLevel()
        XCTAssertEqual(made.id, "f1")
        XCTAssertEqual(AdminServer.sent("/api/tiers")?["name"] as? String, "Founders")
        XCTAssertEqual(m.levelState.newName, "")

        AdminServer.refuse["DELETE /api/tiers/gold"] = "in use"
        let kept = await m.deleteLevel(try gold(m))
        XCTAssertEqual(kept, AdminLevelWords.deleteNo)
        AdminServer.refuse = [:]
        level = ["id": "gold", "name": "Gold", "members": [String](), "have": [String]()]
        show()
        let gone = await m.deleteLevel(try gold(m))
        XCTAssertEqual(gone, "")
        XCTAssertNil(m.level("gold"))
    }

    func testAReadingThatFailsLeavesWhatsThere() async throws {
        let m = await model()
        AdminServer.gets["/api/tiers"] = ["error": "not a member"]
        AdminServer.status["/api/tiers"] = 403
        await m.loadLevels()
        XCTAssertEqual(m.levels.count, 1)
        await m.load()
        XCTAssertEqual(m.levels.count, 1)
    }

    // MARK: the price

    func testThePrice() async throws {
        let m = await model()
        m.levelState.prices["gold"] = AdminPrice(try gold(m))
        m.levelState.prices["gold"]?.amount = "5,00,"
        let bad = await m.savePrice(try gold(m))
        XCTAssertEqual(bad, AdminLevelWords.badAmount)
        XCTAssertNil(AdminServer.sent("/api/tiers/gold/price"))
        m.levelState.prices["gold"]?.amount = "7,5"
        m.levelState.prices["gold"]?.interval = "year"
        let said = await m.savePrice(try gold(m))
        XCTAssertEqual(said, "Saved.")
        XCTAssertEqual(AdminServer.sent("/api/tiers/gold/price")?["cents"] as? Int, 750)
        XCTAssertEqual(AdminPrice(try gold(m)).amount, "7.50")
        XCTAssertEqual(AdminLevelWords.line(try gold(m), locale: Locale(identifier: "en_IE")), "€7.50 a year")
        _ = await m.stopSelling(try gold(m))
        XCTAssertEqual(AdminLevelWords.line(try gold(m)), "Not for sale")
        XCTAssertEqual(AdminPrice(try gold(m)).amount, "")
    }

    func testAServerThatWasNeverSetUpForStripe() async throws {
        AdminServer.gets["/api/admin/billing"] = ["platform": true, "available": false]
        let m = await model()
        XCTAssertFalse(m.levelState.noStripe, "no answer isn't a no")
        AdminServer.gets["/api/oauth/config"] = [String: Any]()
        await m.loadLevels()
        XCTAssertTrue(m.levelState.noStripe)
        AdminServer.gets["/api/oauth/config"] = ["client_id": "ca_1"]
        await m.loadLevels()
        XCTAssertFalse(m.levelState.noStripe)
    }

    func testWhatWasTyped() {
        for (typed, cents) in [("5", 500), (" 7.50 ", 750), ("7,5", 750), ("0.05", 5), ("0", 0), ("", 0), ("5.", 0), ("1.234", 0), ("-5", 0), ("100000", 100_000_00), ("100000.01", 0), ("1e3", 0)] {
            XCTAssertEqual(AdminLevelWords.cents(in: typed), cents, typed)
        }
        XCTAssertEqual([0, 500, 750, 705].map(AdminLevelWords.amount), ["", "5", "7.50", "7.05"])
    }

    func testWhatsAskedBeforeTakingSomeoneOut() {
        XCTAssertNil(AdminLevelWords.askTakeOut("Ben", only: false, paid: false))
        XCTAssertEqual(AdminLevelWords.askTakeOut("Ben", only: true, paid: true)?.body,
                       "Nobody else has the key to it yet, so it could never be used again. Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically.")
    }
}
