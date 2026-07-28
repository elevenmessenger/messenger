import XCTest
@testable import LChatCore

// 🤖 The native half of the app-host catalogue contract (docs/native-apps.md):
// AppManifest must decode exactly what appCatalogReport() (web/static/apps.js)
// emits. The web side pins the report's shape in test/appcatalog.test.mjs;
// this file pins the decode of those same shapes, so drift on either side
// breaks a test. The literals here mirror that test's fixtures: a takeover
// app with commands (vault-like) and a chatOnly companion.
final class AppCatalogTests: XCTestCase {
  func testDecodesReport() throws {
    let report = """
    [
      {"name":"vault","title":"Vault","glyph":"🔒","places":["chat"],
       "listed":true,"quiet":false,"member":false,
       "companion":false,"chatOnly":false,"chatReadOnly":false,
       "defaultView":"split","defaultCommand":"",
       "commands":[{"name":"vault","desc":"Save something","args":"<text>","local":false}]},
      {"name":"habits","title":"Habit tracker","glyph":"✅","places":["you"],
       "listed":false,"quiet":false,"member":true,
       "companion":true,"chatOnly":true,"chatReadOnly":false,
       "defaultView":"chat","defaultCommand":"habit",
       "commands":[{"name":"habit","desc":"Log a habit","args":"","local":true}]}
    ]
    """.data(using: .utf8)!
    let catalog = try XCTUnwrap(AppCatalog.decode(reportJSON: report))
    XCTAssertEqual(catalog.count, 2)

    let vault = catalog[0]
    XCTAssertEqual(vault.name, "vault")
    XCTAssertEqual(vault.title, "Vault")
    XCTAssertEqual(vault.glyph, "🔒")
    XCTAssertEqual(vault.places, ["chat"])
    XCTAssertTrue(vault.listed)
    XCTAssertFalse(vault.member)
    // No chatMessage → takeover: render owns the whole surface.
    XCTAssertFalse(vault.companion)
    XCTAssertEqual(vault.commands,
                   [AppManifest.Command(name: "vault", desc: "Save something",
                                        args: "<text>", local: false)])

    let habits = catalog[1]
    XCTAssertTrue(habits.member)
    XCTAssertTrue(habits.companion)
    XCTAssertTrue(habits.chatOnly)
    XCTAssertEqual(habits.defaultView, "chat")
    XCTAssertEqual(habits.defaultCommand, "habit")
  }

  // Undecodable input is "no report", never an empty app set — an empty
  // catalogue would read as "this space has no apps" downstream. A malformed
  // RECORD inside a valid report is dropped alone (per-record tolerance):
  // one odd member-app manifest must not poison the whole catalogue.
  func testUndecodableReportIsNil() {
    XCTAssertNil(AppCatalog.decode(reportJSON: Data("not json".utf8)))
    XCTAssertEqual(AppCatalog.decode(reportJSON: Data(#"[{"name":"x"}]"#.utf8)), [])
  }

  // The record round-trips through Codable losslessly — what the per-origin
  // Keychain park depends on.
  func testRoundTrip() throws {
    let manifest = AppManifest(
      name: "board", title: "Whiteboard", glyph: "🖊️", places: ["chat"],
      listed: true, quiet: false, member: false,
      companion: false, chatOnly: false, chatReadOnly: false,
      defaultView: "split", defaultCommand: "",
      commands: [.init(name: "board", desc: "Open the board", args: "", local: false)])
    let data = try JSONEncoder().encode([manifest])
    XCTAssertEqual(AppCatalog.decode(reportJSON: data), [manifest])
  }
}
