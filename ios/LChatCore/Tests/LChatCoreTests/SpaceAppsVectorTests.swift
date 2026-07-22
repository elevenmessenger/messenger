import XCTest
@testable import LChatCore

// 🤖 Cross-platform event contract tests for the space-apps registry — the
// native fold (SpaceApps.fold, fed by SpaceAppsStore) must match the web's
// spaceapps reducers exactly. Pinned by test/event-vectors/spaceapps.json;
// the web side runs the same vectors in test/event-vectors.test.mjs.
final class SpaceAppsVectorTests: XCTestCase {
  private func fold(seed: [SpaceApps.Item] = [], upTo: Int64 = 0,
                    _ events: [Int64: SpaceApps.Event]) -> [SpaceApps.Item] {
    SpaceApps.fold(seed: seed, upTo: upTo, events: events)
  }

  // spaceapps_install: a member installs an app for everyone in the space.
  func testInstall() {
    let out = fold([1: .init(type: "spaceapps.add", app: "bookmarks", by: "Ana",
                             ts: 1_700_000_000_000, uid: "u-ana")])
    XCTAssertEqual(out, [SpaceApps.Item(id: "bookmarks", by: "Ana",
                                        ts: 1_700_000_000_000, uid: "u-ana")])
  }

  // spaceapps_install_duplicate: idempotent by app name — the original
  // install's attribution (by/ts/uid) is kept, a re-install never rewrites it.
  func testDuplicateInstallKeepsOriginalAttribution() {
    let out = fold([
      1: .init(type: "spaceapps.add", app: "bookmarks", by: "Ana",
               ts: 1_700_000_000_000, uid: "u-ana"),
      2: .init(type: "spaceapps.add", app: "bookmarks", by: "Bob",
               ts: 1_700_000_005_000, uid: "u-bob"),
    ])
    XCTAssertEqual(out, [SpaceApps.Item(id: "bookmarks", by: "Ana",
                                        ts: 1_700_000_000_000, uid: "u-ana")])
  }

  // spaceapps_install_unknown_app: an install naming an app this client
  // doesn't know still folds — it stays inert at read time, so clients on
  // different versions converge on the same log.
  func testUnknownAppFoldsIn() {
    let seed = [SpaceApps.Item(id: "bookmarks", by: "Ana",
                               ts: 1_700_000_000_000, uid: "u-ana")]
    let out = fold(seed: seed, upTo: 1, [
      2: .init(type: "spaceapps.add", app: "someday-app", by: "Ana",
               ts: 1_700_000_010_000, uid: "u-ana"),
    ])
    XCTAssertEqual(out, seed + [SpaceApps.Item(id: "someday-app", by: "Ana",
                                               ts: 1_700_000_010_000, uid: "u-ana")])
  }

  // spaceapps_remove: any member removes a space-wide install.
  func testRemove() {
    let seed = [SpaceApps.Item(id: "bookmarks", by: "Ana",
                               ts: 1_700_000_000_000, uid: "u-ana")]
    let out = fold(seed: seed, upTo: 1, [
      2: .init(type: "spaceapps.remove", app: "bookmarks", by: "Bob",
               ts: 1_700_000_020_000, uid: ""),
    ])
    XCTAssertEqual(out, [])
  }

  // spaceapps_remove_absent: removing an app that isn't installed is a no-op
  // (a remove can race another member's remove).
  func testRemoveAbsentIsNoop() {
    let out = fold([1: .init(type: "spaceapps.remove", app: "bookmarks", by: "Bob",
                             ts: 1_700_000_030_000, uid: "")])
    XCTAssertEqual(out, [])
  }

  // spaceapps_add_malformed: a hostile or malformed install (missing app)
  // folds to a no-op, never a crash. The wire decode enforces the same rule
  // one layer down: no spaceapps.* prefix / no app / undecryptable → nil.
  func testMalformedAddIsNoop() {
    let out = fold([1: .init(type: "spaceapps.add", app: "", by: "Mallory",
                             ts: 1_700_000_040_000, uid: "")])
    XCTAssertEqual(out, [])
  }

  // Fold order is server-message-id order, whatever order pages arrived in.
  func testFoldsInMessageIDOrder() {
    let out = fold([
      3: .init(type: "spaceapps.remove", app: "gif", by: "Ana", ts: 3, uid: "u-ana"),
      1: .init(type: "spaceapps.add", app: "gif", by: "Ana", ts: 1, uid: "u-ana"),
      2: .init(type: "spaceapps.add", app: "bookmarks", by: "Bob", ts: 2, uid: "u-bob"),
    ])
    XCTAssertEqual(out, [SpaceApps.Item(id: "bookmarks", by: "Bob", ts: 2, uid: "u-bob")])
  }

  // Events at or below the snapshot horizon are already inside the seed —
  // refolding them must not double-apply (apps.js foldInto's `mid <= upTo`).
  func testSnapshotHorizonSkipsSeededEvents() {
    let seed = [SpaceApps.Item(id: "gif", by: "Ana", ts: 1, uid: "u-ana")]
    let out = fold(seed: seed, upTo: 10, [
      9: .init(type: "spaceapps.remove", app: "gif", by: "Ana", ts: 9, uid: "u-ana"),
      11: .init(type: "spaceapps.add", app: "vault", by: "Bob", ts: 11, uid: "u-bob"),
    ])
    XCTAssertEqual(out, [SpaceApps.Item(id: "gif", by: "Ana", ts: 1, uid: "u-ana"),
                         SpaceApps.Item(id: "vault", by: "Bob", ts: 11, uid: "u-bob")])
  }

  // The slot-"apps" snapshot decode. New snapshots hold the registry's state
  // under the unified "installs" key (apps.js installsApp) — tolerant of
  // other apps' states sharing the blob.
  func testSnapshotParseUnifiedKey() {
    let json = """
    {"states":{"gif":{"q":""},"installs":{"apps":[{"id":"gif","by":"Ana","ts":1700000000000,"uid":"u-ana"}]}},"upTo":42}
    """.data(using: .utf8)!
    let parsed = SpaceApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 42)
    XCTAssertEqual(parsed?.seed, [SpaceApps.Item(id: "gif", by: "Ana",
                                                 ts: 1_700_000_000_000, uid: "u-ana")])
  }

  // Snapshots written before the registry unification hold the state under
  // the legacy per-family "spaceapps" key — read as a fallback, and a pre-uid
  // row's missing uid decodes to "".
  func testSnapshotParseLegacyKey() {
    let json = """
    {"states":{"spaceapps":{"apps":[{"id":"bookmarks","by":"Ana","ts":7}]}},"upTo":7}
    """.data(using: .utf8)!
    let parsed = SpaceApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 7)
    XCTAssertEqual(parsed?.seed, [SpaceApps.Item(id: "bookmarks", by: "Ana", ts: 7, uid: "")])
  }

  func testSnapshotParseWithoutRegistryState() {
    let json = #"{"states":{"gif":{"q":""}},"upTo":7}"#.data(using: .utf8)!
    let parsed = SpaceApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 7)
    XCTAssertEqual(parsed?.seed, [])
  }

  // The wire decode: a real encrypted spaceapps.add round-trips into an
  // Event; a non-spaceapps type and a missing app both decode to nil (fold
  // input is only ever well-formed installs/removes).
  func testWireDecode() throws {
    let key = try GroupKey(rawKey: Data(repeating: 7, count: 32))
    let add = #"{"type":"spaceapps.add","app":"bookmarks","name":"Ana","ts":1700000000000,"uid":"u-ana"}"#
    let blob = try key.encryptData(Data(add.utf8))
    XCTAssertEqual(SpaceApps.event(blob, key: key),
                   SpaceApps.Event(type: "spaceapps.add", app: "bookmarks", by: "Ana",
                                   ts: 1_700_000_000_000, uid: "u-ana"))
    let chat = try key.encryptData(Data(#"{"type":"chat","text":"hi"}"#.utf8))
    XCTAssertNil(SpaceApps.event(chat, key: key))
    let missing = try key.encryptData(Data(#"{"type":"spaceapps.add","name":"Mallory"}"#.utf8))
    XCTAssertNil(SpaceApps.event(missing, key: key))
  }
}
