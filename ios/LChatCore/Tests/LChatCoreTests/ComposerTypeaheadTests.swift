import XCTest
@testable import LChatCore

// Parity + drift gates for the composer typeahead brain. The EMOJI and
// BOT_COMMANDS gates don't use hand-copied expectations — they PARSE the JS
// sources (web/static/emoji.js, web/static/bot-commands.js) from the repo and
// compare every entry in both directions, so adding an emoji on the web fails
// this test until the Swift map follows.
final class ComposerTypeaheadTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)                 // …/Tests/LChatCoreTests/this.swift
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
    }

    // Parse `key: "value"` / `"key": "value"` pairs from a JS object literal.
    private func parseJSMap(_ file: String, from marker: String) throws -> [String: String] {
        let source = try String(contentsOf: repoRoot.appending(path: file), encoding: .utf8)
        guard let start = source.range(of: marker),
              let end = source.range(of: "};", range: start.upperBound ..< source.endIndex) else {
            XCTFail("couldn't find \(marker) in \(file)")
            return [:]
        }
        let body = String(source[start.upperBound ..< end.lowerBound])
        let re = try NSRegularExpression(pattern: "(?:\"([^\"]+)\"|([A-Za-z0-9_+\\-]+))\\s*:\\s*\"([^\"]+)\"")
        var out: [String: String] = [:]
        let ns = body as NSString
        for m in re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let key = m.range(at: 1).location != NSNotFound
                ? ns.substring(with: m.range(at: 1))
                : ns.substring(with: m.range(at: 2))
            out[key] = ns.substring(with: m.range(at: 3))
        }
        return out
    }

    func testEmojiMapMatchesEmojiJS() throws {
        let js = try parseJSMap("web/static/emoji.js", from: "export const EMOJI = {")
        XCTAssertFalse(js.isEmpty)
        XCTAssertEqual(EMOJI, js, "Swift EMOJI map has drifted from web/static/emoji.js")
    }

    func testBotCommandsMatchBotCommandsJS() throws {
        let js = try parseJSMap("web/static/bot-commands.js", from: "export const BOT_COMMANDS = {")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: botCommands.map { ($0.name, $0.desc) }), js,
                       "Swift botCommands has drifted from web/static/bot-commands.js")
    }

    // ---- command availability without a bot --------------------------------

    private func commandNames(hasBot: Bool) -> [String] {
        typeaheadItems(ComposerToken(kind: .command, query: "", start: 0),
                       roster: [], myUserId: "me", hasBot: hasBot)
            .compactMap { if case .command(let name, _) = $0 { return name } else { return nil } }
    }

    func testBotlessChatStillOffersClientAnsweredCommands() {
        // A DM with no AI agent must still offer what the client answers
        // itself: the panel commands (/emoji, /gif — the command-host webview,
        // #497), /me, and theming (SlashCommands.swift) — and nothing that
        // only a bot could answer (/help would post into the void). Ordered
        // like the web's commandCatalog: panels, /me, /integrity, then the bot floor.
        XCTAssertEqual(commandNames(hasBot: false), ["/emoji", "/gif", "/me", "/integrity", "/theme", "/themes"])
    }

    func testBotfulChatOffersTheFullFloor() {
        // Ten commands exist with a bot present but the typeahead caps at 8
        // (the web's cap too) — the ordering guarantees the victims are the
        // TAIL of the bot list (/light, /profile), never /me, /integrity, or a
        // panel command.
        XCTAssertEqual(commandNames(hasBot: true),
                       ["/emoji", "/gif", "/me", "/integrity", "/help", "/theme", "/themes", "/dark"])
        // Every bot command is still reachable the moment its prefix is typed —
        // the cap hides, it never disables.
        for expected in botCommands.map(\.name) {
            let q = ComposerToken(kind: .command, query: String(expected.dropFirst()), start: 0)
            let names = typeaheadItems(q, roster: [], myUserId: "me", hasBot: true)
                .compactMap { if case .command(let name, _) = $0 { return name } else { return nil } }
            XCTAssertTrue(names.contains(expected), "\(expected) unreachable with a bot present")
        }
    }

    // ---- composerToken (ui.js) parity -------------------------------------

    func testCommandToken() {
        XCTAssertEqual(composerToken("/the"), ComposerToken(kind: .command, query: "the", start: 0))
        XCTAssertNil(composerToken("/theme lag"), "caret past the name → args, no menu")
        XCTAssertNil(composerToken("hi /theme"), "commands only at the start")
        // Caret before the slash: web slice(1, 0) → "" — must not trap.
        XCTAssertEqual(composerToken("/help", caret: 0),
                       ComposerToken(kind: .command, query: "", start: 0))
    }

    func testEmojiToken() {
        XCTAssertEqual(composerToken("so :ta"), ComposerToken(kind: .emoji, query: "ta", start: 3))
        XCTAssertNil(composerToken("so :"), "a bare colon is punctuation")
        XCTAssertNil(composerToken("10:30"), "mid-word colon (times) is not a trigger")
    }

    func testMentionToken() {
        XCTAssertEqual(composerToken("hey @Ja"), ComposerToken(kind: .mention, query: "Ja", start: 4))
        XCTAssertEqual(composerToken("@"), ComposerToken(kind: .mention, query: "", start: 0))
        XCTAssertNil(composerToken("paul@rte"), "an email's @ is not a trigger")
    }

    func testCaretMidText() {
        // Caret inside ":ta|da later" still finds the emoji token.
        XCTAssertEqual(composerToken(":tada later", caret: 3),
                       ComposerToken(kind: .emoji, query: "ta", start: 0))
    }

    // ---- emojiMatches / emojify (emoji.js) parity --------------------------

    func testEmojiMatchesRanking() {
        let tada = emojiMatches("tada")
        XCTAssertEqual(tada.first?.emoji, "🎉")
        // Prefix hits rank before substring hits.
        let star = emojiMatches("star")
        XCTAssertEqual(star.first?.code, "star")
        // Aliases de-dupe to one glyph (laughing/satisfied are both 😆).
        let glyphs = emojiMatches("s", limit: 50).map(\.emoji)
        XCTAssertEqual(glyphs.count, Set(glyphs).count)
    }

    func testEmojify() {
        XCTAssertEqual(emojify("well :tada: then :+1:"), "well 🎉 then 👍")
        XCTAssertEqual(emojify("at 10:30 sharp"), "at 10:30 sharp")
        XCTAssertEqual(emojify(":not_a_real_code:"), ":not_a_real_code:")
    }

    // ---- typeaheadItems (shell.js) parity ----------------------------------

    private let roster = [
        RosterEntry(user_id: "u1", label: "James", label_blob: nil, public_key: "k", avatar: nil, is_agent: nil),
        RosterEntry(user_id: "u2", label: "Paul", label_blob: nil, public_key: "k", avatar: nil, is_agent: nil),
        RosterEntry(user_id: "u3", label: "Eleven", label_blob: nil, public_key: "k", avatar: nil, is_agent: true),
    ]

    func testMentionCandidatesExcludeSelf() {
        let tok = ComposerToken(kind: .mention, query: "", start: 0)
        let items = typeaheadItems(tok, roster: roster, myUserId: "u2", hasBot: true)
        XCTAssertEqual(items.map(\.insert), ["@James ", "@Eleven "])
    }

    func testCommandCandidatesAreBotGated() {
        // Theming is client-answered (SlashCommands.swift), so it shows with or
        // without a bot; a bot-only command like /help gates on hasBot.
        let the = ComposerToken(kind: .command, query: "the", start: 0)
        XCTAssertEqual(typeaheadItems(the, roster: roster, myUserId: "u2", hasBot: true).map(\.insert),
                       ["/theme ", "/themes "])
        XCTAssertEqual(typeaheadItems(the, roster: roster, myUserId: "u2", hasBot: false).map(\.insert),
                       ["/theme ", "/themes "])
        let he = ComposerToken(kind: .command, query: "he", start: 0)
        XCTAssertEqual(typeaheadItems(he, roster: roster, myUserId: "u2", hasBot: true).map(\.insert),
                       ["/help "])
        XCTAssertTrue(typeaheadItems(he, roster: roster, myUserId: "u2", hasBot: false).isEmpty)
    }

    // App-local verbs (web commandCatalog(threadId)): they show in the owning
    // thread with or without a bot, lead the list, and prefix-filter like the rest.
    func testAppCommandsListedWithoutBotAndLeadWithOne() {
        let add = AppDefaultCommand.localCommands(appID: "todo")
        let bare = ComposerToken(kind: .command, query: "", start: 0)
        XCTAssertEqual(typeaheadItems(bare, roster: roster, myUserId: "u2", hasBot: false,
                                      appCommands: add).map(\.insert),
                       ["/add ", "/emoji ", "/gif ", "/me ", "/integrity ", "/theme ", "/themes "],
                       "no bot → the local verb leads; client-answered floor follows")
        XCTAssertEqual(typeaheadItems(bare, roster: roster, myUserId: "u2", hasBot: true,
                                      appCommands: add).map(\.insert).first,
                       "/add ", "with a bot the local verb leads the catalog")
        let miss = ComposerToken(kind: .command, query: "he", start: 0)
        XCTAssertTrue(typeaheadItems(miss, roster: roster, myUserId: "u2", hasBot: false,
                                     appCommands: add).isEmpty,
                      "prefix filtering applies to app commands too")
        XCTAssertEqual(AppDefaultCommand.localCommands(appID: nil).count, 0)
        XCTAssertEqual(AppDefaultCommand.localCommands(appID: "poll").count, 0,
                       "apps with no default-command spec offer no in-thread verbs")
    }
}

// 🤖 Phase 3 (docs/native-apps.md): a thread's live commandItems() rows drive
// the "/" menu — the web's own per-thread catalogue — with the hard-coded
// floor standing only until they land.
final class TypeaheadRowsTests: XCTestCase {
    private let rows = [
        CommandRow(name: "/todo", desc: "add a to-do — lands in your To-do", bot: false),
        CommandRow(name: "/board", desc: "open the whiteboard", bot: false),
        CommandRow(name: "/help", desc: "what I can do", bot: true),
    ]
    private let token = ComposerToken(kind: .command, query: "", start: 0)

    func testRowsDriveTheMenu() {
        let items = typeaheadItems(token, roster: [], myUserId: "u1", hasBot: true, rows: rows)
        let names: [String] = items.compactMap {
            if case .command(let name, _) = $0 { return name } else { return nil }
        }
        // Row order is the web's ranking; /integrity (native-only, absent
        // from the web catalogue) rides along.
        XCTAssertEqual(names, ["/todo", "/board", "/help", "/integrity"])
    }

    func testBotRowsGateOnABot() {
        let items = typeaheadItems(token, roster: [], myUserId: "u1", hasBot: false, rows: rows)
        let names: [String] = items.compactMap {
            if case .command(let name, _) = $0 { return name } else { return nil }
        }
        XCTAssertFalse(names.contains("/help"))
        XCTAssertTrue(names.contains("/todo"))
    }

    func testEmptyRowsKeepTheHardCodedFloor() {
        let items = typeaheadItems(token, roster: [], myUserId: "u1", hasBot: false, rows: [])
        let names: [String] = items.compactMap {
            if case .command(let name, _) = $0 { return name } else { return nil }
        }
        XCTAssertEqual(names, ["/emoji", "/gif", "/me", "/integrity", "/theme", "/themes"])
    }
}
