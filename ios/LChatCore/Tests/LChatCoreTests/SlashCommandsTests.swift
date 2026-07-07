import XCTest
@testable import LChatCore

// 🤖 The native slash router — /me, /theme, /themes, /help, and fallthrough.
final class SlashCommandsTests: XCTestCase {
    func testMe() {
        XCTAssertEqual(SlashCommand.parse("/me waves", meName: "Paul"), .me("Paul waves"))
        XCTAssertEqual(SlashCommand.parse("/me", meName: "Paul"), .sendAsMessage) // bare /me
    }
    func testTheme() {
        XCTAssertEqual(SlashCommand.parse("/theme lagoon", meName: "P"), .setTheme("lagoon"))
        XCTAssertEqual(SlashCommand.parse("/theme Lit Room", meName: "P"), .setTheme("litroom"))
        XCTAssertEqual(SlashCommand.parse("/theme nonsense", meName: "P"), .openThemes)
        XCTAssertEqual(SlashCommand.parse("/theme", meName: "P"), .openThemes)
        XCTAssertEqual(SlashCommand.parse("/themes", meName: "P"), .openThemes)
    }
    func testHelpAndFallthrough() {
        XCTAssertEqual(SlashCommand.parse("/help", meName: "P"), .help)
        XCTAssertEqual(SlashCommand.parse("/dark", meName: "P"), .sendAsMessage)   // bot-owned
        XCTAssertEqual(SlashCommand.parse("/profile", meName: "P"), .sendAsMessage)
        XCTAssertEqual(SlashCommand.parse("hello", meName: "P"), .sendAsMessage)
        XCTAssertEqual(SlashCommand.parse("/", meName: "P"), .sendAsMessage) // lone slash
    }
    func testLoneSlashIsMessage() {
        XCTAssertEqual(SlashCommand.parse("/ hey", meName: "P"), .sendAsMessage)
    }
}
