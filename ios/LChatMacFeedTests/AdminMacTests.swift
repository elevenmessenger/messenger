import AppKit
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

// 🤖 Settings with a space this person runs, in the app's real Settings window
// over a real space (tools/admin-space.mjs), pressed the way VoiceOver does.
// AdminUITests is the iPhone's. Run through `./tools/dev test admin mac`;
// without its space this skips. It refuses to run in any host but the isolated
// one, and what it joins is kept in memory (Keychain.testItems).
@MainActor
final class AdminMacTests: MacScreenTestCase {
    private var space: String { ProcessInfo.processInfo.environment["ADMIN_SPACE"] ?? "" }
    /// A server that can't do what AdminUITests.older says.
    private var older: Bool { ProcessInfo.processInfo.environment["OLDER"] != nil }
    private var look: String { ProcessInfo.processInfo.environment["LOOK"] ?? "light" }
    private var app: MacAppState!

    override func setUp() async throws {
        try XCTSkipIf(space.isEmpty, "Run ./tools/dev test admin mac.")
        XCTAssertTrue(Bundle.main.bundleIdentifier?.hasSuffix(".feedtest") == true, "never over a real sign-in")
        Keychain.testItems = [:]
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        forget()
        UserDefaults.standard.removeObject(forKey: "admin_spaces")
        app = nil
    }

    /// The made-up spaces, this test's and any that another one left.
    private func forget() {
        for chat in app?.chats ?? [] where chat.url.contains("127.0.0.1") || chat.url.contains("localhost") { app.remove(chat) }
    }
    private func get(_ path: String) async throws -> String {
        let (data, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: space + path)))
        return String(decoding: data, as: UTF8.self)
    }
    private func db(_ q: String, _ want: String, line: UInt = #line) async throws {
        var got = ""
        for _ in 0..<50 {
            got = try await get("/sql?q=" + XCTUnwrap(q.addingPercentEncoding(withAllowedCharacters: .alphanumerics)))
            if got == want { return }
            await pause(0.1)
        }
        XCTAssertEqual(got, want, line: line)
    }
    private func gone(_ text: String, line: UInt = #line) async {
        for _ in 0..<80 {
            if !items().contains(where: { $0.words.contains(text) }) { return }
            await pause(0.1)
        }
        XCTFail("“\(text)” is still there", line: line)
    }

    private func closedAsksNothing(_ inst: SavedInstance) async throws {
        let spaces = AdminSpaces.shared, active = NSApplication.didBecomeActiveNotification
        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.people))
        await see("Aoife")
        let model = AdminModel.shared(for: app.spaceLives.live(for: inst).store)
        window.close()
        await pause(1)
        XCTAssertFalse(window.isVisible)
        spaces.asked = [:]
        let reads = model.turn
        for _ in 0..<3 { NotificationCenter.default.post(name: active, object: NSApp); await pause(0.4) }
        XCTAssertEqual(spaces.asked, [:])
        XCTAssertEqual(model.turn, reads, "the page it was open at read the space")

        // Open again it's where it was, asks once, and not again so soon.
        MacSettingsRoute.shared.open()
        await see("Aoife")
        await pause(0.5)
        // Whoever's using this Mac may be in another app, which keeps the front.
        if !window.isKeyWindow { NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window); await pause(0.2) }
        XCTAssertEqual(Set(spaces.asked.keys), [inst.id])
        let first = spaces.asked
        for _ in 0..<3 { NotificationCenter.default.post(name: active, object: NSApp); await pause(0.2) }
        XCTAssertEqual(spaces.asked, first)
    }

    private func reports(_ inst: SavedInstance) async throws {
        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.reports))
        await see("Open, 2")
        await see("From Dara, in Rehearsals. Today, ")
        picture("reports-\(look)", whole: true)
        await press("Finn: spam")
        await see("What Dara said")
        await see("Cheap concert tickets")
        await see("Remove from Rehearsals")
        picture("report-\(look)", whole: true)
        await press("Remove an access level…")
        await see("Access level to remove")
        await see("Sopranos")
        await pause(0.5)
        picture("level-\(look)", whole: true)
        await press("Cancel")
        await gone("Access level to remove")
        await press("Send Finn a warning…")
        await see("Someone reported how you’ve behaved here.")
        await pause(0.5)
        picture("warning-\(look)", whole: true)
        await press("Send the warning")
        await see("Closed by Aoife. A warning was sent.")
        try await db("SELECT count(*) FROM messages m JOIN threads t ON t.id = m.thread_id WHERE t.kind = 'dm'", "1")
        try await db("SELECT count(*) FROM reports WHERE action = 'warned'", "1")
        MacSettingsRoute.shared.show(.space(inst.id), at: .log)
        await see("Aoife warned Finn")
        picture("log-\(look)", whole: true)
    }

    private func invites(_ inst: SavedInstance) async throws {
        MacSettingsRoute.shared.show(.space(inst.id), at: .asking)
        await see("I sang alto with the old choir.")
        picture("asking-\(look)", whole: true)
        await press("Let Grace in")
        await gone("I sang alto with the old choir.")
        try await db("SELECT count(*) FROM instance_keys WHERE user_id IN (SELECT user_id FROM join_requests WHERE status = 'approved')", "1")

        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.invites))
        await see("You let each person in. 1 join")
        await see("Members can invite people")
        picture("invites-\(look)", whole: true)
        await press("Newsletter")
        await see("“Anyone with the link” needs Eleven in this space")
        await see("Joined lately")
        picture("link-\(look)", whole: true)
        await press("Pause this link")
        await see("Paused. 1 join")
        try await db("SELECT paused FROM join_links", "1")
        await press("Give it a new address")
        await see("Replace the “Newsletter” link with a new address?")
        await press("Give it a new address")
        try await db("SELECT count(*) FROM join_links WHERE revoked_at > 0", "1")

        MacSettingsRoute.shared.show(.space(inst.id), at: .newLink)
        await see("They send their name and a note")
        AdminModel.shared(for: app.spaceLives.live(for: inst).store).newLink.name = "Open day"
        await pause(0.3)
        picture("newlink-\(look)", whole: true)
        await press("Create link")
        await see("No one has joined yet")
        try await db("SELECT count(*) FROM join_links WHERE label = 'Open day'", "1")
        guard case .joinLink = MacSettingsRoute.shared.path.last else { return XCTFail("the new link isn't up") }
        XCTAssertEqual(MacSettingsRoute.shared.path.count, 1, "back from it is the list")
        await press("Delete this link")
        await see("It stops working at once.")
        await press("Delete this link")
        for _ in 0..<50 where !MacSettingsRoute.shared.path.isEmpty { await pause(0.1) }
        XCTAssertEqual(MacSettingsRoute.shared.path, [])
    }

    private func settings(_ inst: SavedInstance) async throws {
        let chat = try XCTUnwrap(app.chats.first { $0.origin?.absoluteString == inst.origin })
        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.profile))
        await see("Change photo")
        await see("Tuesdays at 7 in the old boathouse.")
        XCTAssertTrue(items().contains { $0.words == "Name Harbour Choir" }, "a field is named once: \(items().map(\.words).filter { $0.contains("Name") })")
        await pause(0.5)
        picture("profile-\(look)", whole: true)
        let model = AdminModel.shared(for: app.spaceLives.live(for: inst).store)
        model.draft[.name] = "Harbour Singers"
        await press("Save")
        await see("Saved.")
        try await db("SELECT value FROM config WHERE key = 'group_name'", "Harbour Singers")
        for _ in 0..<50 where app.serverName(chat) != "Harbour Singers" { await pause(0.1) }
        XCTAssertEqual(app.serverName(chat), "Harbour Singers", "the rail's name for it")
        await press("Describe it")
        await see("What’s in the photo?")
        await press("Cancel")
        await gone("What’s in the photo?")
        await press("Remove photo")
        await see("Photo removed.")
        await see("Upload photo")
        try await db("SELECT count(*) FROM instance_avatar", "0")
        XCTAssertNil(app.avatars[chat.id])
        await press("Seal the space's name and photo")
        await see("Sealed. Invite links you make from now on will open it.")
        try await db("SELECT value FROM config WHERE key = 'group_name'", "")
        picture("sealed-\(look)", whole: true)
        await press("Seal the space's name and photo")
        await see("Not sealed any more.")
        try await db("SELECT value FROM config WHERE key = 'group_name'", "Harbour Singers")
        model.draft[.name] = "Harbour Choir"
        await press("Save")
        try await db("SELECT value FROM config WHERE key = 'group_name'", "Harbour Choir")

        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.server))
        await see("Install updates automatically")
        picture("server-\(look)", whole: true)
        await press("Install updates automatically")
        await see("Download new versions automatically")
        try await db("SELECT value FROM config WHERE key = 'update_auto'", "0")
        await press("Send test notification")
        await see("Sent to 0 devices.")
        await press("Names and photos won’t open")
        await see("Open groups will become invite-only.")
        picture("repair-\(look)", whole: true)
    }

    private func apps(_ inst: SavedInstance) async throws {
        let route = MacSettingsRoute.shared, model = AdminModel.shared(for: app.spaceLives.live(for: inst).store)
        route.show(.space(inst.id), at: .topic(.apps))
        await see("Turning something off stops new use.")
        await see("Incoming webhooks")
        await pause(0.5)
        picture("apps-\(look)", whole: true)
        await press("AI replies")
        await see("Bots will only answer commands.")
        try await db("SELECT value FROM config WHERE key = 'ai_enabled'", "0")
        await press("AI replies")
        await gone("Bots will only answer commands.")

        route.show(.space(inst.id), at: .bots)
        await see("No bots yet.")
        route.show(.space(inst.id), at: .newBot)
        await see("A bot added here runs on a computer or server of yours.")
        model.apps.newBot.name = "Quill"
        await pause(0.3)
        picture("newbot-\(look)", whole: true)
        await press("Add this bot")
        await see("This is the link for the computer it runs on.")
        XCTAssertEqual(route.path.count, 1, "back from it is the list")
        guard case .bot(let id) = route.path.last else { return XCTFail("the new bot isn't up") }
        await press("Copy link")
        await see("Link copied.")
        await see("What it does")
        picture("bot-\(look)", whole: true)
        model.apps.bots[id]?.told.what = "Takes notes"
        await press("Save")
        await see("Saved.")
        try await db("SELECT description FROM bot_configs WHERE user_id = '\(id)'", "Takes notes")
        await press("Remove this bot")
        await see("Its messages will be deleted too.")
        await press("Remove this bot")
        for _ in 0..<50 where !route.path.isEmpty { await pause(0.1) }
        try await db("SELECT count(*) FROM users WHERE id = '\(id)'", "0")
        XCTAssertNil(model.apps.link, "a link is only shown once")

        route.show(.space(inst.id), at: .installed)
        await see("No apps installed yet.")
        route.show(.space(inst.id), at: .pasteApp)
        await see("An installed app can read everything the person using it can read.")
        model.apps.pasteName = "knots"
        model.apps.pasteCode = "export const app = {};"
        await pause(0.3)
        picture("paste-\(look)", whole: true)
        await press("Install")
        await see("Installed knots.")
        picture("app-\(look)", whole: true)
        try await db("SELECT count(*) FROM custom_apps", "1")
        await press("Delete this app")
        await see("Delete the app “knots” for everyone?")
        await press("Delete this app")
        try await db("SELECT count(*) FROM custom_apps", "0")
    }

    private func levels(_ inst: SavedInstance) async throws {
        let route = MacSettingsRoute.shared, model = AdminModel.shared(for: app.spaceLives.live(for: inst).store)
        route.show(.space(inst.id), at: .newLevel)
        await see("Make this level")
        model.levelState.newName = "Founders"
        await pause(0.3)
        await press("Make this level")
        await see("To keep a group to this level, you need to be in it yourself.")
        XCTAssertEqual(route.path.count, 1, "back from it is the list")
        guard case .level(let id) = route.path.last else { return XCTFail("the new level isn't up") }
        picture("level-page-\(look)", whole: true)
        await press("Members")
        await see("Dara")
        await press("Dara")
        let key = "SELECT count(*) FROM tier_keys WHERE tier_id = '\(id)'"
        try await db(key, "1") // made here, for her
        await pause(0.5)
        picture("level-members-\(look)", whole: true)
        await press("Dara")
        await see("Nobody else has the key to it yet, so it could never be used again.")
        await press("Remove from this level")
        await see("This level can’t be used any more")
        try await db(key, "0")
        await press("Delete this level")
        await see("The people in it stay in the space.")
        await press("Delete this level")
        try await db("SELECT count(*) FROM tiers", "2")

        // Ben is put in a level somewhere else, with nobody else open to give him
        // its key. Told so by the space, this app does.
        let store = model.store, sopranos = try XCTUnwrap(model.levels.first { $0.name == "Sopranos" }).id
        let problem = await model.put(try XCTUnwrap(model.person(store.myUserId)), in: try XCTUnwrap(model.level(sopranos)), true)
        XCTAssertEqual(problem, "")
        let holders = "SELECT count(*) FROM tier_keys WHERE tier_id = '\(sopranos)'"
        try await db(holders, "3") // and Dara and Finn, who had been waiting
        _ = try await get("/level?id=" + sopranos)
        try await db(holders, "4")

        // This server takes no payments, so as if it did, until it's asked.
        route.show(.space(inst.id), at: .topic(.levels))
        await see("Sopranos")
        await pause(0.5)
        model.levelState.pay = AdminPay(platform: true, available: true, account_id: "acct_1ExAmPlE")
        await see("5.5% of each payment goes to Eleven.")
        picture("levels-\(look)", whole: true)
        route.show(.space(inst.id), at: .levelPrice(try XCTUnwrap(model.levels.first).id))
        await see("Anyone paying now keeps the price they started with.")
        await pause(0.5)
        picture("level-price-\(look)", whole: true)
    }

    /// Last: it takes everyone's names away.
    private func newKey(_ inst: SavedInstance) async throws {
        let store = app.spaceLives.live(for: inst).store, before = store.instanceKey()
        MacSettingsRoute.shared.show(.space(inst.id), at: .repair)
        await press("Start with a new key…")
        await see("What’s listed above can’t be brought back.")
        await press("Start with a new key")
        await see("Done. A new key has been made")
        try await db("SELECT count(*) FROM instance_keys", "1") // this app's
        XCTAssertNotNil(store.instanceKey())
        XCTAssertNotEqual(store.instanceKey(), before)
        XCTAssertEqual(store.roster.first { $0.user_id == store.myUserId }.map(store.displayName), "Aoife")
    }

    /// Admin's chat in the main window: a line this app writes, its button, and Settings.
    private func chat(_ inst: SavedInstance) async throws {
        let store = app.spaceLives.live(for: inst).store, route = MacSettingsRoute.shared
        AdminUpdates.shared.inUse = { true } // whether or not the host is in front
        defer { AdminUpdates.shared.inUse = { ChatSocket.appIsActive() } }
        window = try XCTUnwrap(SpaceWindows.shared.window(of: app))
        app.openChat(try XCTUnwrap(store.threads.first(where: \.isAdminChat), "its pages make the chat").id, in: inst)
        await see("What’s new in Eleven is posted here, along with new reports and requests to join.")
        _ = try await get("/ask")
        for _ in 0..<150 where !items().contains(where: { $0.words == "See who" }) { await pause(0.1) }
        await see("2 people are asking to join.") // Hugo still is
        XCTAssertFalse(items().contains { $0.role == kAXTextAreaRole }, "nobody writes here")
        await pause(0.5)
        picture("adminchat-\(look)", whole: true)
        await press("See who")
        XCTAssertEqual(route.pane, .space(inst.id))
        XCTAssertEqual(route.path, [.asking])
        await press("Settings")
        XCTAssertEqual(route.path, [], "its first page")
    }

    func testAnAdminSeesToTheirSpace() async throws {
        // The app's own main window, and Settings before there's a space.
        for _ in 0..<50 where app == nil {
            app = NSApp.windows.lazy.compactMap { SpaceWindows.shared.state(for: $0) }.first
            await pause(0.1)
        }
        guard app != nil else { return XCTFail("no main window") }
        forget()
        NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        MacSettingsRoute.shared.show(.general)
        for _ in 0..<50 where window == nil {
            window = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && $0.styleMask.contains(.titled) }
            await pause(0.1)
        }
        XCTAssertNotNil(window, "Settings didn't open")
        guard window != nil, await see("Advanced") else { return }
        await pause(0.3)
        XCTAssertTrue(window.styleMask.contains(.resizable), "it can be made bigger")
        XCTAssertFalse(items().contains { $0.words.contains("Spaces you run") }, "nobody who runs no space sees this")
        picture("settings-\(look)", whole: true)

        let inst = try await SpaceClaim.claim(setupLink: try await get("/link"), screenName: "Aoife")
        app.addInstance(inst)
        await see("Spaces you run")
        await see("Harbour Choir")

        // From the space's menu: its first page.
        MacSettingsRoute.shared.show(.space(inst.id))
        await see("2 reports")
        await see("About Finn")
        await see("Grace and Hugo")
        XCTAssertEqual(AdminSpaces.shared.waiting[inst.id], 4)
        picture("home-\(look)", whole: true)

        await press("People")
        if !older { await see("Named in 2 reports") }
        await see("Invited 3 days ago")
        await see("Dara")
        picture("people-\(look)", whole: true)

        await press("Dara")
        if older {
            await see("Remove from the space")
            XCTAssertFalse(items().contains { $0.words.contains("Make an admin") }, "it can't be done there")
        } else {
            await press("Make an admin")
            await see("Make Dara an admin?")
            picture("make-\(look)", whole: true)
            await press("Make an admin")
            await see("Dara is an admin now.")
            try await db("SELECT count(*) FROM users WHERE role='admin'", "3")
        }
        picture("person-\(look)", whole: true)

        try await reports(inst)
        try await invites(inst)
        try await settings(inst)
        try await apps(inst)
        try await levels(inst)

        // Another way in, at a person's page, and what isn't native yet.
        let finn = try await get("/sql?q=" + "SELECT%20DISTINCT%20reported_id%20FROM%20reports")
        MacSettingsRoute.shared.show(.space(inst.id), at: .person(finn))
        if !older { await see("Invited by Ben") }
        await press("Remove and ban")
        await see("They could still come back as a new person")
        await press("Remove and ban")
        try await db("SELECT count(*) FROM bans", "1")
        for _ in 0..<50 where !MacSettingsRoute.shared.path.isEmpty { await pause(0.1) }
        XCTAssertEqual(MacSettingsRoute.shared.path, [], "back to the list it was opened over")
        await see("People")

        MacSettingsRoute.shared.show(.space(inst.id), at: .topic(.levels))
        await see("Committee")

        MacSettingsRoute.shared.choose(.general)
        await gone("Named in")
        await pause(1)
        XCTAssertFalse(items().contains { $0.presses && $0.words == "Back" }, "nothing to go back to: \(items().map(\.words))")
        XCTAssertTrue(window.styleMask.contains(.resizable), "still")
        XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isEnabled, true)
        XCTAssertEqual(window.toolbarStyle, .unified)
        picture("general-\(look)", whole: true)

        let settings = window!
        try await chat(inst)
        window = settings

        // Closed, it asks nothing of any space, however often the app comes forward.
        try await closedAsksNothing(inst)

        // The card the Mac shows for someone in a chat, with the same two buttons.
        let store = app.spaceLives.live(for: inst).store
        let ben = try XCTUnwrap(store.roster.first { store.displayName(for: $0) == "Ben" }).user_id
        let card = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        card.isReleasedWhenClosed = false
        card.title = "Card"
        card.contentViewController = NSHostingController(rootView: MemberProfileSheet(store: store, uid: ben) { _ in EmptyView() })
        card.makeKeyAndOrderFront(nil)
        window = card
        await see("Mute Ben")
        await pause(0.5)
        XCTAssertGreaterThan(card.frame.height, 300)
        picture("card-\(look)")
        await press("Remove from the space")
        await see("Remove Ben from this space?")
        await press("Remove from the space")
        try await db("SELECT count(*) FROM users WHERE id = '\(ben)'", "0")
        try await db("SELECT count(*) FROM bans", "1")
        card.close()
        window = settings
        try await newKey(inst)

        // Signed out of the space while it's showing.
        MacSettingsRoute.shared.show(.space(inst.id))
        await see("Hugo") // Grace is in
        if let chat = app.chats.first(where: { $0.origin?.absoluteString == inst.origin }) { app.remove(chat) }
        await gone("Spaces you run")
        XCTAssertEqual(MacSettingsRoute.shared.pane, .general)
    }
}
