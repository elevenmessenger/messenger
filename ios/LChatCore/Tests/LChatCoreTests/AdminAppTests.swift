import Foundation
import XCTest
@testable import LChatCore

// 🤖 Admin's Apps and bots on the iPhone and Mac: what's sent when something is
// changed, and what's kept when another admin got in first. The server is made
// up (AdminServer.swift).
@MainActor
final class AdminAppTests: XCTestCase {
    private let me = ECIES.generateUserKeypair()
    private let origin = "https://admin-apps.test"
    private let config = "/api/admin/bots/pip/config"

    override func setUp() async throws {
        AdminServer.reset()
        Keychain.testItems = [:]
        AdminServer.gets = [
            "/api/admin/users": ["users": [
                ["id": "aoife", "label": "Aoife", "joined": true, "role": "admin"],
                ["id": "pip", "label": "Pip", "joined": true, "is_agent": true, "kind": "ai"],
                ["id": "new", "label": "Quill", "joined": false, "is_agent": true, "kind": "ai"],
                ["id": "hook", "label": "Builds", "joined": true, "is_agent": true, "kind": "webhook"],
            ]],
            "/api/admin/reports": ["reports": [Any]()],
            "/api/admin/join-requests": ["requests": [Any]()],
            "/api/tiers": ["tiers": [Any]()],
            "/api/group": ["name": "Harbour Choir", "avatar": false],
            "/api/admin/settings": ["ai_models": ["provider": "Acme", "default": "small", "models": [["id": "small", "label": "Small"], ["id": "big", "label": "Big"]]]],
            "/api/admin/apps": ["apps": [["name": "songs", "version": 3, "size": 2048, "updated_at": 1_700_000_000], ["name": "tides", "size": 10, "updated_at": 1_700_000_000, "on_disk": true]]],
            config: ["description": "Keeps time", "system_prompt": "Be brief.", "docs": "", "listen": "mention", "model": "", "available_to_members": false, "later": ["kept": true]] as [String: Any],
        ]
    }
    override func tearDown() async throws { Keychain.testItems = nil; AdminServer.reset() }

    private func model() async -> AdminModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AdminServer.self]
        let instance = SavedInstance(origin: origin, deviceToken: "t", screenName: "Aoife", userPub: me.pub, userPriv: me.priv, myUserId: "aoife")
        let m = AdminModel(store: ThreadStore(instance: instance), api: LChatAPI(baseURL: URL(string: origin)!, token: "t", session: URLSession(configuration: config)))
        await m.load()
        await m.loadSpace()
        return m
    }

    // MARK: what the space allows

    func testASwitchThatWorkedStays() async throws {
        let m = await model()
        XCTAssertNil(m.space?.settings.bots_enabled, "an older server says nothing, and it's on")
        let said = await m.setFeature(["bots_enabled": false]) { $0.bots_enabled = false }
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent("/api/admin/settings") as? [String: Bool], ["bots_enabled": false])
        AdminServer.status["/api/admin/settings"] = 500
        let failed = await m.setFeature(["ai_enabled": false]) { $0.ai_enabled = false }
        XCTAssertEqual(failed, AdminWords.failed)
        XCTAssertNil(m.space?.settings.ai_enabled)
    }

    // MARK: bots

    func testWebhooksArentListedAsBots() async {
        let m = await model()
        XCTAssertEqual(m.bots.map(\.id), ["pip", "new"])
    }

    func testSavingABotChangesOnlyWhatWasWritten() async throws {
        let m = await model()
        await m.loadBot("pip")
        XCTAssertEqual(m.apps.bots["pip"]?.told.what, "Keeps time")
        XCTAssertEqual(m.apps.bots["pip"]?.told.byName, false)
        m.apps.bots["pip"]?.told.how = "Be kind."
        // Another admin, meanwhile.
        var now = AdminServer.gets[config] as! [String: Any]
        now["docs"] = "No shoes on deck."
        AdminServer.gets[config] = now
        await m.loadBot("pip")
        XCTAssertEqual(m.apps.bots["pip"]?.told.how, "Be kind.", "what's being written isn't touched")
        AdminServer.does = { path, body, _, _ in
            if path == "/api/admin/bots/pip/config" { AdminServer.gets[path] = body }
            return nil
        }
        let said = await m.saveBot("pip")
        XCTAssertEqual(said, "Saved.")
        let sent = try XCTUnwrap(AdminServer.sent(config))
        XCTAssertEqual(sent["system_prompt"] as? String, "Be kind.")
        XCTAssertEqual(sent["docs"] as? String, "No shoes on deck.")
        XCTAssertEqual(sent["listen"] as? String, "mention", "not written, so as it was")
        XCTAssertEqual((sent["later"] as? [String: Bool])?["kept"], true)
        XCTAssertEqual(m.apps.bots["pip"]?.told.knows, "No shoes on deck.")
        XCTAssertEqual(m.apps.bots["pip"]?.changed, false)
        // Nothing written, nothing sent.
        let n = AdminServer.posts.count
        let again = await m.saveBot("pip")
        XCTAssertEqual(again, "Saved.")
        XCTAssertEqual(AdminServer.posts.count, n)
    }

    func testWhatCouldntBeSavedIsKept() async {
        let m = await model()
        await m.loadBot("pip")
        m.apps.bots["pip"]?.told.listed = true
        AdminServer.gets[config] = nil // it can't be read first, so nothing is sent
        let n = AdminServer.posts.count
        let said = await m.saveBot("pip")
        XCTAssertEqual(said, AdminWords.failed)
        XCTAssertEqual(AdminServer.posts.count, n)
        XCTAssertEqual(m.apps.bots["pip"]?.told.listed, true)
        XCTAssertEqual(m.apps.bots["pip"]?.changed, true)
    }

    func testAddingABot() async throws {
        let m = await model()
        let nameless = await m.addBot()
        XCTAssertEqual(nameless.problem, AdminAppWords.needName)
        XCTAssertTrue(AdminServer.all("/api/admin/key-invites").isEmpty)

        m.apps.newBot.name = " Quill "
        m.apps.newBot.told.what = "Takes notes"
        m.apps.newBot.told.byName = true
        AdminServer.status["/api/admin/key-invites"] = 500
        let failed = await m.addBot()
        XCTAssertEqual(failed.problem, AdminAppWords.addFailed)
        XCTAssertEqual(m.apps.newBot.name, " Quill ", "nothing written is lost")

        AdminServer.status = [:]
        AdminServer.replies["/api/admin/key-invites"] = ["user_id": "new"]
        let made = await m.addBot()
        XCTAssertEqual(made.id, "new")
        let sent = try XCTUnwrap(AdminServer.sent("/api/admin/key-invites"))
        XCTAssertEqual(sent["label"] as? String, "Quill")
        XCTAssertEqual(sent["agent"] as? Bool, true)
        XCTAssertEqual(sent["description"] as? String, "Takes notes")
        XCTAssertEqual(sent["listen"] as? String, "name")
        XCTAssertEqual(sent["available_to_members"] as? Bool, true)
        XCTAssertEqual(m.apps.newBot, AdminNewBot())
        // The link is what's in the invite, and the server never has its secret.
        let link = try XCTUnwrap(m.apps.link)
        XCTAssertEqual(link.bot, "new")
        XCTAssertTrue(link.link.hasPrefix(origin + "/join/join#"), "the form a bot is given")
        let t = try XCTUnwrap(SpaceClaim.inviteSecret(fromFragment: String(link.link.split(separator: "#")[1])))
        XCTAssertEqual(try InviteCrypto.derive(t).id, sent["id"] as? String)
        XCTAssertFalse(String(describing: sent).contains(t))
    }

    func testANewLinkIsForTheSameBot() async throws {
        let m = await model()
        AdminServer.replies["/api/admin/key-invites"] = ["user_id": "new"]
        let said = await m.newLink(for: try XCTUnwrap(m.bot("new")))
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent("/api/admin/key-invites")?["user_id"] as? String, "new")
        XCTAssertNil(AdminServer.sent("/api/admin/key-invites")?["label"], "its name stays")
        XCTAssertEqual(m.apps.link?.bot, "new")
    }

    func testRemovingABotSaysWhetherItHasJoined() async throws {
        let m = await model()
        AdminServer.status["/api/admin/users/pip/remove"] = 500
        let said = await m.remove(bot: try XCTUnwrap(m.bot("pip")))
        XCTAssertEqual(said, AdminWords.failed)
        _ = await m.remove(bot: try XCTUnwrap(m.bot("new")))
        XCTAssertEqual(AdminServer.sent("/api/admin/users/new/remove")?["member"] as? Bool, false)
        XCTAssertEqual(AdminServer.sent("/api/admin/users/pip/remove")?["member"] as? Bool, true)
    }

    // MARK: installed apps

    func testInstallingAnApp() async {
        let m = await model()
        await m.loadInstalled()
        XCTAssertEqual(m.apps.installed?.map(\.name), ["songs", "tides"])
        let bad = await m.install("My app", "x")
        XCTAssertEqual(bad, AdminAppWords.badName)
        let empty = await m.install("knots", " \n")
        XCTAssertEqual(empty, AdminAppWords.noCode)
        XCTAssertTrue(AdminServer.posts.isEmpty)
        let said = await m.install("knots", "export default {}")
        XCTAssertEqual(said, "")
        XCTAssertEqual(AdminServer.sent("PUT /api/admin/apps/knots") as? [String: String], ["source": "export default {}"])
        XCTAssertEqual(m.apps.fresh, "knots")
        AdminServer.status["PUT /api/admin/apps/knots"] = 500
        let failed = await m.install("knots", "x")
        XCTAssertEqual(failed, AdminAppWords.notInstalled)
    }

    func testDeletingAnApp() async throws {
        let m = await model()
        await m.loadInstalled()
        let songs = try XCTUnwrap(m.apps.installed?.first)
        AdminServer.status["DELETE /api/admin/apps/songs"] = 500
        let failed = await m.delete(songs)
        XCTAssertEqual(failed, AdminAppWords.notDeleted)
        XCTAssertEqual(m.apps.installed?.count, 2)
        AdminServer.status = [:]
        AdminServer.gets["/api/admin/apps"] = nil // a reading that fails doesn't bring it back
        let said = await m.delete(songs)
        XCTAssertEqual(said, "")
        XCTAssertEqual(m.apps.installed?.map(\.name), ["tides"])
    }

    // MARK: the words

    func testTheModelsABotCanBeGiven() {
        let list = AdminModels(provider: "Acme", default: "small", models: [.init(id: "small", label: "Small"), .init(id: "big", label: nil)])
        XCTAssertEqual(AdminAppWords.models(list, saved: "").map(\.label), ["Default model (Small)", "Small", "big"])
        XCTAssertEqual(AdminAppWords.models(list, saved: "old").last?.label, "old (not offered by Acme)")
        XCTAssertEqual(AdminAppWords.models(nil, saved: "").map(\.label), ["Default model"])
        XCTAssertEqual(AdminAppWords.models(nil, saved: "old").last?.label, "old (not offered by this provider)")
    }

    func testNamesAndLines() {
        XCTAssertEqual(AdminAppWords.name(from: "Song-Book.JS"), "song-book")
        XCTAssertTrue(AdminAppWords.valid("song-book-2"))
        for bad in ["", "song book", "../x", "Song", "a\n"] { XCTAssertFalse(AdminAppWords.valid(bad), bad) }
        let on = AdminInstalledApp(name: "tides", version: nil, size: 10, updated_at: 1_700_000_000, on_disk: true)
        XCTAssertTrue(AdminAppWords.line(on).hasPrefix(formatBytes(10) + ", updated "))
        XCTAssertTrue(AdminAppWords.line(AdminInstalledApp(name: "songs", version: 1200, size: 10, updated_at: 0)).hasPrefix("Version \(1200.formatted()), "))
        XCTAssertEqual(AdminAppWords.cut("ab👨‍👩‍👧", 5), "ab")
    }
}
