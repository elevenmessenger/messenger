import XCTest

// 🤖 Admin in the real app, over a real space: what's waiting, everyone here,
// and what an admin does on one person's page. Run through `./tools/dev test
// admin`, which starts the space (tools/admin-space.mjs); without it this skips.
@MainActor final class AdminUITests: XCTestCase {
    private let app = XCUIApplication()
    private var space: String { ProcessInfo.processInfo.environment["ADMIN_SPACE"] ?? "" }
    /// A server from before #1867 and #1871 (LCHAT_SERVER): it can't change who's
    /// an admin, and doesn't say who invited someone or by which link they came,
    /// how many reports name them, or the name of somebody who's in no chat with
    /// this admin.
    private var older: Bool { ProcessInfo.processInfo.environment["OLDER"] != nil }
    private var look: String { ProcessInfo.processInfo.environment["LOOK"] ?? "light" }

    func testAnAdminSeesToTheirSpace() async throws {
        // Over an older server, all that's different, not only the first.
        continueAfterFailure = false
        try XCTSkipIf(space.isEmpty, "Run ./tools/dev test admin.")
        app.launchEnvironment = ["LCHAT_DEV_JOIN": try await get("/link"), "LCHAT_HOME_BASE": space]
        if look == "dark" { app.launchEnvironment["LCHAT_TEST_DARK"] = "1" }
        if look == "largest" { app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()

        openSpace()
        app.buttons["New chat"].firstMatch.tap()
        press("Admin")

        // What's waiting, and the topics.
        see("2 reports")
        see("About Finn")
        see("2 people asking to join")
        see("Grace and Hugo")
        try check("home")
        try await invites()
        try await settings()
        try await apps()
        try await levels()
        try await chat()
        press("People")

        // Everyone, and a search.
        let isla = older ? "Pending invite, Invited 3 days ago" : "Isla"
        see(older ? "Finn" : "Named in 2 reports")
        try check("people")
        scrollTo(isla)
        see("Invited 3 days ago")
        app.swipeDown()
        app.swipeDown()
        let search = app.searchFields["Search people"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("nobody")
        see("No one here has that name.")
        search.buttons.firstMatch.tap()
        search.typeText("dara")
        XCTAssertTrue(app.buttons.matching(starts("Finn")).firstMatch.waitForNonExistence(timeout: 5))
        press("Dara")

        // Making an admin, once it's been asked about.
        if older {
            see("Remove from the space")
            see("Make an admin", gone: true)
        } else {
            press("Make an admin")
            see("Make Dara an admin?")
            try check("make", audit: false)
            choose("Cancel")
            press("Make an admin")
            choose("Make an admin")
            see("Dara is an admin now.")
            try await db("SELECT role FROM users WHERE id IN (SELECT reporter_id FROM reports) ORDER BY role", "admin\nmember")
        }
        back()
        clearSearch()

        // Removing someone, who then isn't in the list.
        press("Finn")
        if !older { see("Invited by Ben") }
        see("Sopranos")
        try check("person")
        try await reports()
        press("Remove and ban")
        see("They could still come back as a new person")
        try check("ban", audit: false)
        choose("Remove and ban")
        XCTAssertTrue(app.buttons.matching(starts("Finn")).firstMatch.waitForNonExistence(timeout: 15))
        see("Aoife")
        try await db("SELECT count(*) FROM bans", "1")

        // An invite nobody has used: a new link, then none.
        scrollTo(isla)
        press(isla)
        see("Hasn’t joined yet.")
        press("Resend link")
        XCTAssertTrue(app.buttons["Copy link"].waitForExistence(timeout: 10))
        try check("invited")
        press("Cancel this invite")
        choose("Cancel this invite")
        XCTAssertTrue(app.buttons.matching(starts(isla)).firstMatch.waitForNonExistence(timeout: 15))

        // Somebody this admin shares no chat with.
        app.swipeDown()
        press("Chidi")
        press("Message")
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForExistence(timeout: 10))
        try await db("SELECT count(*) FROM threads WHERE kind = 'dm'", "2") // Finn's, for the warning, and Chidi's

        // The same two on someone's card, from their chat and from a group's.
        let people = try await get("/sql?q=SELECT%20count(*)%20FROM%20users")
        app.buttons.matching(starts("Chidi")).firstMatch.tap()
        try card("card", press: "Remove from the space")
        try await db("SELECT count(*) + 1 FROM users", people)
        try await db("SELECT count(*) FROM bans", "1")

        app.terminate()
        app.launchEnvironment["LCHAT_DEV_JOIN"] = nil
        app.launch()
        openSpace()
        app.staticTexts["Rehearsals"].firstMatch.tap()
        let members = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Rehearsals' AND label CONTAINS 'member'")).firstMatch
        XCTAssertTrue(members.waitForExistence(timeout: 10))
        members.tap()
        app.buttons.matching(NSPredicate(format: "label ENDSWITH 'Ben'")).firstMatch.tap()
        try card("card-member", press: "Remove and ban")
        try await db("SELECT count(*) + 2 FROM users", people)
        try await db("SELECT count(*) FROM bans", "2")
    }

    /// The people asking to join, then the links, and back.
    private func invites() async throws {
        press("2 people asking to join")
        see("I sang alto with the old choir.")
        see("Newsletter link, today")
        try check("asking")
        press("Let Grace in")
        XCTAssertTrue(app.buttons["Let Grace in"].waitForNonExistence(timeout: 15))
        try await db("SELECT count(*) FROM instance_keys WHERE user_id IN (SELECT user_id FROM join_requests WHERE status = 'approved')", "1") // from this phone
        press("Decline Hugo")
        see("No one’s waiting.")
        try await db("SELECT count(*) FROM join_requests WHERE status = 'pending'", "0")
        back()

        press("Invites and links")
        see("You let each person in. 1 join")
        try check("invites")
        let can = app.switches["Members can invite people"].firstMatch
        scrollTo("Invite an admin…")
        can.switches.firstMatch.tap()
        see("Members can now invite people.")
        try await db("SELECT value FROM config WHERE key = 'user_invites_enabled'", "1")
        press("Invite an admin…")
        XCTAssertTrue(app.buttons["Copy link"].waitForExistence(timeout: 10))

        press("Newsletter")
        see("“Anyone with the link” needs Eleven in this space")
        if !older { see("Newsletter link, today") } // Grace
        try check("link")
        press("Copy link")
        see("Link copied.")
        press("How many people")
        choose("Up to 10")
        see("1 of 10 joins used")
        press("Pause this link")
        see("Paused. 1 of 10 joins used")
        press("Turn this link back on")
        press("Give it a new address")
        see("Replace the “Newsletter” link with a new address?")
        choose("Give it a new address")
        try await db("SELECT count(*) FROM join_links WHERE revoked_at > 0", "1")
        see("Joined lately", gone: true)
        press("Delete this link")
        choose("Delete this link")
        try await db("SELECT count(*) FROM join_links WHERE revoked_at > 0", "2")

        // With a bot here, a link can let people straight in.
        _ = try await get("/sql?q=" + "INSERT INTO users(id,label,created_at,is_agent) VALUES('bot','Bot',1,1); INSERT INTO bot_configs(user_id,available_to_members,updated_at) VALUES('bot',1,1); INSERT INTO instance_keys(user_id,wrapped) VALUES('bot','x'); INSERT INTO device_tokens(token_hash,user_id,created_at,last_seen) VALUES('bot','bot',1,1)".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
        press("New join link…")
        see("They send their name and a note")
        press("Create link")
        see("Give the link a name first.")
        XCTAssertTrue(look(for: { app.textFields.firstMatch.exists && clear(app.textFields.firstMatch) }), "no name field")
        app.textFields.firstMatch.tap()
        app.textFields.firstMatch.typeText("Open day\n")
        press("Anyone with the link")
        see("They won't be in any group until someone adds them.")
        try check("newlink")
        press("Create link")
        press("Who gets in")
        choose("You let each person in")
        try await db("SELECT label || approval FROM join_links WHERE revoked_at = 0", "Open daymanual")
        press("Who gets in")
        choose("Anyone with the link")
        see("Anyone who finds this link can join.")
        try check("anyone", audit: false)
        choose("Let anyone in")
        try await db("SELECT approval FROM join_links WHERE revoked_at = 0", "auto")
        back()
        see("Anyone with the link. No one has joined yet")
        back()
        see("2 reports")
    }

    /// Name and photo, then Server, and back.
    private func settings() async throws {
        press("Name and photo")
        see("Change photo")
        try check("profile")
        press("Describe it")
        let alt = app.textFields["What’s in the photo?"].firstMatch
        XCTAssertTrue(alt.waitForExistence(timeout: 5))
        alt.typeText(", at night\n")
        see("Saved.")
        try await db("SELECT value FROM config WHERE key = 'server_avatar_alt'", "A harbour, at night")
        press("See the invitation")
        see("You're invited to Harbour Choir")
        try check("invitation")
        let email = app.textFields["Email"].firstMatch
        XCTAssertTrue(look(for: { email.exists && clear(email) }), "no email field")
        email.tap()
        email.typeText(" again\n")
        see("the email address has to be a real one")
        XCTAssertTrue(look(for: { email.exists && clear(email) }))
        // After the last letter, which in the largest text takes more than one go.
        for _ in 0..<5 where (email.value as? String ?? "").contains(".") {
            email.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
            email.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 60))
        }
        app.navigationBars.buttons["Save"].tap()
        see("Saved.")
        try await db("SELECT value FROM config WHERE key = 'admin_email'", "")
        let seal = app.switches["Seal the space's name and photo"].firstMatch
        see("Messages are always locked, either way.")
        XCTAssertTrue(look(for: { seal.exists && clear(seal) }), "no switch")
        seal.switches.firstMatch.tap()
        see("Sealed. Invite links you make from now on will open it.")
        try check("sealed")
        try await db("SELECT value FROM config WHERE key = 'branding_sealed'", "1")
        try await db("SELECT value FROM config WHERE key = 'group_name'", "")
        back()

        press("Server")
        see("Install updates automatically")
        try check("server")
        press("Send test notification")
        see("Sent to 0 devices.")
        press("Names and photos won’t open")
        see("Open groups will become invite-only.")
        try check("repair")
        press("Start with a new key…")
        see("What’s listed above can’t be brought back.")
        choose("Cancel")
        back()
        let auto = app.switches["Install updates automatically"].firstMatch
        XCTAssertTrue(look(for: { auto.exists && clear(auto) }))
        auto.switches.firstMatch.tap()
        see("Download new versions automatically")
        try await db("SELECT value FROM config WHERE key = 'update_auto'", "0")
        back()
        see("2 reports")
    }

    /// Apps and bots: a switch, a bot added, changed and removed, an app installed and deleted.
    private func apps() async throws {
        press("Apps and bots")
        see("Turning something off stops new use.")
        try check("apps")
        let ai = app.switches["AI replies"].firstMatch
        ai.switches.firstMatch.tap()
        see("Bots will only answer commands.")
        try await db("SELECT value FROM config WHERE key = 'ai_enabled'", "0")
        ai.switches.firstMatch.tap()
        see("Bots will only answer commands.", gone: true)
        try await db("SELECT count(*) FROM config WHERE key = 'ai_enabled' AND value = '0'", "0")

        press("Bots")
        see("Answers when it’s mentioned")
        press("Add a bot…")
        see("A bot added here runs on a computer or server of yours.")
        try check("newbot")
        press("Add this bot")
        see("Give the bot a name first.")
        write("Quill\n", in: "Name")
        press("Add this bot")
        see("This is the link for the computer it runs on.")
        press("Copy link")
        see("Link copied.")
        try check("bot")
        try await db("SELECT available_to_members FROM bot_configs JOIN users ON id = user_id WHERE label = 'Quill'", "1")
        write("Takes notes\n", in: "What it does")
        app.navigationBars.buttons["Save"].tap()
        see("Saved.")
        try await db("SELECT description FROM bot_configs JOIN users ON id = user_id WHERE label = 'Quill'", "Takes notes")
        press("Remove this bot")
        see("Its messages will be deleted too.")
        choose("Remove this bot")
        see("Add a bot…")
        see("Quill", gone: true)
        back()

        press("Installed apps")
        see("An installed app can read everything the person using it can read.")
        see("No apps installed yet.")
        press("Paste the code…")
        XCTAssertTrue(app.navigationBars["Paste the code"].waitForExistence(timeout: 10))
        press("Install", exactly: true) // and not the way back, "Installed apps"
        see("App names are lowercase letters, digits, and dashes only.")
        write("knots\n", in: "Name")
        write("export const app = {};", in: "Code")
        try check("paste")
        press("Install", exactly: true) // and not the way back, "Installed apps"
        see("Installed knots.")
        try check("app")
        try await db("SELECT source FROM custom_apps WHERE name = 'knots'", "export const app = {};")
        press("Delete this app")
        see("Delete the app “knots” for everyone?")
        choose("Delete this app")
        see("No apps installed yet.")
        try await db("SELECT count(*) FROM custom_apps", "0")
        back()
        back()
        see("2 reports")
    }

    /// Access levels: one made, somebody put in it and taken out, and deleted.
    private func levels() async throws {
        press("Access levels")
        see("A level is a set of people.")
        see("Sopranos")
        try check("levels")
        press("New level…")
        press("Make this level")
        see("Give the level a name first.")
        write("Founders\n", in: "Name") // which makes it, as Done does
        see("To keep a group to this level, you need to be in it yourself.")
        try check("level")
        press("Members")
        let dara = app.switches.matching(starts("Dara")).firstMatch
        XCTAssertTrue(look(for: { dara.exists && clear(dara) }), "no Dara")
        dara.switches.firstMatch.tap()
        let key = "SELECT count(*) FROM tier_keys k JOIN tiers t ON t.id = k.tier_id WHERE t.name = 'Founders'"
        try await db(key, "1") // made here, for her
        try check("levelmembers")
        dara.switches.firstMatch.tap()
        see("Nobody else has the key to it yet, so it could never be used again.")
        choose("Remove from this level")
        see("This level can’t be used any more")
        try await db(key, "0")
        press("Delete this level")
        see("The people in it stay in the space.")
        choose("Delete this level")
        see("New level…")
        try await db("SELECT count(*) FROM tiers", "2")

        // Ben is put in a level somewhere else, with nobody else open to give him
        // its key. Told so by the space, this app does.
        press("Sopranos")
        press("Members")
        let me = app.switches.matching(starts("Aoife")).firstMatch
        XCTAssertTrue(look(for: { me.exists && clear(me) }), "no Aoife")
        me.switches.firstMatch.tap()
        let holders = "SELECT count(*) FROM tier_keys k JOIN tiers t ON t.id = k.tier_id WHERE t.name = 'Sopranos'"
        try await db(holders, "3") // and Dara and Finn, who had been waiting
        let id = try await get("/sql?q=" + "SELECT id FROM tiers WHERE name = 'Sopranos'".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
        _ = try await get("/level?id=" + id)
        try await db(holders, "4")
        back()
        back()
        back()
        see("2 reports")
    }

    /// Admin's chat: a line for somebody asking, its button, and Settings.
    private func chat() async throws {
        back() // the list of chats
        _ = try await get("/ask")
        // This app writes it, once it has given a browser time to.
        let row = app.staticTexts["Admin"].firstMatch
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Someone is asking to join.'")).firstMatch.waitForExistence(timeout: 40), "no line in the list")
        row.tap()
        see("Someone is asking to join.")
        XCTAssertFalse(app.textViews.firstMatch.exists, "nobody writes here")
        try check("adminchat", audit: false)
        press("See who")
        see("Ivy")
        see("Poster link, today")
        back()
        press("Settings")
        see("2 reports")
        see("1 person asking to join")
    }

    private func write(_ words: String, in label: String, line: UInt = #line) {
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)", label, XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue)).firstMatch
        // After a mistake the page puts the cursor there itself.
        if !field.exists || field.value(forKey: "hasKeyboardFocus") as? Bool != true {
            XCTAssertTrue(look(for: { field.exists && clear(field) }), "no “\(label)” to write in", line: line)
            field.tap()
        }
        field.typeText(words)
    }

    /// From Finn's page to one of the reports about them, a warning, and back.
    private func reports() async throws {
        if older {
            back()
            back()
            press("Reports")
        } else {
            press("Named in 2 reports")
        }
        see("A report is one side of the story.")
        see("Open, 2")
        see("From Dara, in Rehearsals. Today, ")
        try check("reports")
        press("Finn: spam")
        see("What Dara said")
        see("Third time this week.")
        see("Cheap concert tickets")
        try check("report")
        scrollTo("Remove from Rehearsals")
        see("Remove an access level…")
        press("Send Finn a warning…")
        let words = app.descendants(matching: .any).matching(NSPredicate(format: "value BEGINSWITH 'Someone reported how'")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        try check("warning")
        press("Send the warning")
        see("Closed by Aoife. A warning was sent.")
        try check("report-closed")
        try await db("SELECT count(*) FROM messages m JOIN threads t ON t.id = m.thread_id WHERE t.kind = 'dm'", "1")
        try await db("SELECT group_concat(status || action, ' ') FROM (SELECT * FROM reports ORDER BY status)", "open resolvedwarned")
        back()
        see("Open, 1")
        app.buttons["Closed"].firstMatch.tap()
        see("Closed by Aoife. A warning was sent.")
        press("What admins have done")
        see("Aoife warned Finn")
        if !older { see("Aoife made Dara an admin") }
        try check("log")
        back()
        back()
        if older {
            press("People")
            press("Finn")
        } else {
            see("Invited by Ben")
        }
    }

    private func openSpace() {
        // It has its name once it's been opened.
        let row = app.staticTexts.matching(NSPredicate(format: "label IN {'Harbour Choir', 'Unnamed space'}")).firstMatch
        // In the largest text it's below the fold.
        for _ in 0..<20 where !(row.waitForExistence(timeout: 2) && row.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(row.isHittable, "never joined")
        row.tap()
        XCTAssertTrue(app.staticTexts["Rehearsals"].waitForExistence(timeout: 20))
    }

    /// Someone's card is up: down to that button, and through its question.
    private func card(_ name: String, press label: String) throws {
        XCTAssertTrue(app.buttons["Close profile"].waitForExistence(timeout: 10))
        try check(name)
        press(label)
        try check(name + "-ask", audit: false)
        choose(label)
        XCTAssertTrue(app.buttons["Close profile"].waitForNonExistence(timeout: 15), "the card is still up")
    }

    private func starts(_ label: String) -> NSPredicate { NSPredicate(format: "label BEGINSWITH %@", label) }

    private func see(_ text: String, gone: Bool = false, line: UInt = #line) {
        let found = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        if gone { return XCTAssertTrue(found.waitForNonExistence(timeout: 10), "“\(text)” is still there", line: line) }
        XCTAssertTrue(look(for: { found.exists }), "never saw “\(text)”", line: line)
    }

    /// The first on this page that can be pressed, after scrolling to it.
    private func press(_ label: String, exactly: Bool = false, line: UInt = #line) {
        scrollTo(label, exactly: exactly, line: line)
        guard let b = app.buttons.matching(exactly ? NSPredicate(format: "label == %@", label) : starts(label)).allElementsBoundByIndex.last(where: clear) else { return }
        // A press while the page is still moving only stops it.
        var at = b.frame
        for _ in 0..<10 { Thread.sleep(forTimeInterval: 0.2); if b.frame == at { break }; at = b.frame }
        b.tap()
    }

    /// Its middle isn't under the bar at the top or, where there is one, the search field.
    private func clear(_ b: XCUIElement) -> Bool {
        b.isHittable && (b.frame.height < 60 || (b.frame.midY > 120 && b.frame.midY < app.frame.height - (app.searchFields.firstMatch.exists ? 110 : 50)))
    }

    private func scrollTo(_ label: String, exactly: Bool = false, line: UInt = #line) {
        let b = app.buttons.matching(exactly ? NSPredicate(format: "label == %@", label) : starts(label))
        XCTAssertTrue(look(for: { b.allElementsBoundByIndex.contains(where: clear) }), "couldn't reach “\(label)”", line: line)
    }

    /// Waits for it, then looks further down the page, and back up. A list only
    /// has the rows that are on screen.
    private func look(for there: () -> Bool) -> Bool {
        for _ in 0..<16 { if there() { return true }; Thread.sleep(forTimeInterval: 0.5) }
        for _ in 0..<10 { app.swipeUp(velocity: .slow); if there() { return true } }
        for _ in 0..<20 { app.swipeDown(velocity: .slow); if there() { return true } }
        return false
    }

    /// An answer to the question that's up.
    private func choose(_ label: String, line: UInt = #line) {
        let sheet = app.sheets.firstMatch.exists ? app.sheets.firstMatch : app.alerts.firstMatch
        let b = sheet.exists ? sheet.buttons[label] : app.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex.last!
        XCTAssertTrue(b.waitForExistence(timeout: 5), "no answer “\(label)”", line: line)
        b.tap()
    }

    private func back() { app.navigationBars.buttons.firstMatch.tap() }

    private func clearSearch() {
        let search = app.searchFields["Search people"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        if search.buttons.firstMatch.waitForExistence(timeout: 3) { search.buttons.firstMatch.tap() }
        let close = app.buttons.matching(NSPredicate(format: "label IN[c] {'close', 'cancel'}")).firstMatch
        if close.waitForExistence(timeout: 3) { close.tap() }
    }

    private func check(_ name: String, audit: Bool = true) throws {
        Thread.sleep(forTimeInterval: 0.6)
        if let dir = ProcessInfo.processInfo.environment["SHOTS"] {
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appending(path: "admin-\(name)-\(look).png"))
        }
        guard audit else { return }
        try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription, .trait, .elementDetection, .contrast, .hitRegion]) { issue in
            print("AUDIT \(name) \(self.look): \(issue.compactDescription) \(issue.element?.label ?? "")")
            return true
        }
    }

    private func get(_ path: String) async throws -> String {
        String(decoding: try await URLSession.shared.data(from: URL(string: space + path)!).0, as: UTF8.self)
    }

    private func db(_ q: String, _ want: String, line: UInt = #line) async throws {
        var got = ""
        for _ in 0..<20 {
            got = try await get("/sql?q=" + q.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
            if got == want { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertEqual(got, want, line: line)
    }
}
