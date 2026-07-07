import XCTest
@testable import LChatCore

// 🤖 Parity + drift gates for the default-command rule (the web's apps.js
// defaultCommandFor + chat.js composer routing). The drift gates PARSE
// web/static/apps/todo.js from the repo, so changing the web app's
// defaultCommand, placeholder, or chatIntro fails here until Swift follows.
final class AppDefaultCommandTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
    }

    // The first "…"-quoted value after `key:` in a JS source.
    private func jsString(_ source: String, key: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: key + "\\s*:\\s*\\n?\\s*\"([^\"]+)\""),
              let m = re.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let r = Range(m.range(at: 1), in: source) else { return nil }
        return String(source[r])
    }

    // ---- gating (apps.js defaultCommandFor) --------------------------------

    func testSpecGating() {
        XCTAssertNotNil(AppDefaultCommand.spec(appID: "todo", hasBot: false))
        XCTAssertNil(AppDefaultCommand.spec(appID: "todo", hasBot: true),
                     "an LLM member makes plain text a real message again")
        XCTAssertNil(AppDefaultCommand.spec(appID: "remind", hasBot: false),
                     "no default declared on the web yet")
        XCTAssertNil(AppDefaultCommand.spec(appID: nil, hasBot: false))
    }

    // ---- routing (chat.js composer) ----------------------------------------

    func testPlainTextRoutes() throws {
        let dc = try XCTUnwrap(AppDefaultCommand.spec(appID: "todo", hasBot: false))
        XCTAssertEqual(AppDefaultCommand.route("buy milk", spec: dc), "buy milk")
        XCTAssertEqual(AppDefaultCommand.route("  buy milk  ", spec: dc), "buy milk")
        XCTAssertNil(AppDefaultCommand.route("   ", spec: dc))
    }

    func testLocalVerbRoutesWithVerbStripped() throws {
        let dc = try XCTUnwrap(AppDefaultCommand.spec(appID: "todo", hasBot: false))
        XCTAssertEqual(AppDefaultCommand.route("/add buy milk", spec: dc), "buy milk")
        XCTAssertEqual(AppDefaultCommand.route("/ADD buy milk", spec: dc), "buy milk")
        XCTAssertNil(AppDefaultCommand.route("/add", spec: dc), "bare verb — nothing to add")
        XCTAssertNil(AppDefaultCommand.route("/add   ", spec: dc))
    }

    func testOtherSlashTextNeverRoutes() throws {
        let dc = try XCTUnwrap(AppDefaultCommand.spec(appID: "todo", hasBot: false))
        XCTAssertNil(AppDefaultCommand.route("/theme lagoon", spec: dc),
                     "a leading / always means command, never content")
        XCTAssertNil(AppDefaultCommand.route("/added to cart", spec: dc),
                     "the verb must be its own token, not a prefix")
    }

    // ---- drift gates vs web/static/apps/todo.js ----------------------------

    func testSpecMatchesTodoJS() throws {
        let js = try String(contentsOf: repoRoot.appending(path: "web/static/apps/todo.js"),
                            encoding: .utf8)
        let dc = try XCTUnwrap(AppDefaultCommand.specs["todo"])
        XCTAssertEqual(jsString(js, key: "defaultCommand"), dc.command,
                       "Swift default command has drifted from todo.js")
        XCTAssertEqual(jsString(js, key: "composerPlaceholder"), dc.placeholder,
                       "Swift placeholder has drifted from todo.js")
    }

    func testChatIntroMatchesTodoJS() throws {
        let js = try String(contentsOf: repoRoot.appending(path: "web/static/apps/todo.js"),
                            encoding: .utf8)
        XCTAssertEqual(jsString(js, key: "chatIntro"), AppChatProjection.intros["todo"],
                       "native To-do intro has drifted from todo.js chatIntro")
    }
}
