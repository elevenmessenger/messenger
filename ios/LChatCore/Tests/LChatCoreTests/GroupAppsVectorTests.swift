import XCTest
@testable import LChatCore

// 🤖 Cross-platform event contract tests for the group-apps registry —
// the native fold (GroupApps.fold, fed by ChatFeedModel) must match the web's
// groupapps reducers exactly. Pinned by test/event-vectors/groupapps.json;
// the web side runs the same vectors in test/event-vectors.test.mjs.
final class GroupAppsVectorTests: XCTestCase {
  private func fold(seed: [GroupApps.Item] = [], upTo: Int64 = 0,
                    _ events: [Int64: GroupApps.Event]) -> [GroupApps.Item] {
    GroupApps.fold(seed: seed, upTo: upTo, events: events)
  }

  // groupapps_add: a member adds a trusted app to the group.
  func testAdd() {
    let out = fold([1: .init(type: "groupapps.add", app: "todo", by: "Ana", ts: 1_700_000_000_000)])
    XCTAssertEqual(out, [GroupApps.Item(id: "todo", by: "Ana", ts: 1_700_000_000_000)])
  }

  // groupapps_add_duplicate: idempotent by app name — the original add's
  // attribution is kept, a duplicate never rewrites by/ts.
  func testDuplicateAddKeepsOriginalAttribution() {
    let out = fold([
      1: .init(type: "groupapps.add", app: "todo", by: "Ana", ts: 1_700_000_000_000),
      2: .init(type: "groupapps.add", app: "todo", by: "Bob", ts: 1_700_000_005_000),
    ])
    XCTAssertEqual(out, [GroupApps.Item(id: "todo", by: "Ana", ts: 1_700_000_000_000)])
  }

  // groupapps_remove: removing folds the app out again.
  func testRemove() {
    let out = fold([
      1: .init(type: "groupapps.add", app: "todo", by: "Ana", ts: 1_700_000_000_000),
      2: .init(type: "groupapps.remove", app: "todo", by: "Ana", ts: 1_700_000_010_000),
    ])
    XCTAssertEqual(out, [])
  }

  // groupapps_add_malformed: an add with no app name is a no-op, never a crash.
  func testMalformedAddIsNoop() {
    let out = fold([1: .init(type: "groupapps.add", app: "", by: "Mallory", ts: 0)])
    XCTAssertEqual(out, [])
  }

  // groupapps_remove_missing: removing an app that isn't added is a no-op.
  func testRemoveMissingIsNoop() {
    let out = fold([1: .init(type: "groupapps.remove", app: "todo", by: "Ana", ts: 0)])
    XCTAssertEqual(out, [])
  }

  // Fold order is server-message-id order, whatever order pages arrived in.
  func testFoldsInMessageIDOrder() {
    let out = fold([
      3: .init(type: "groupapps.remove", app: "todo", by: "Ana", ts: 3),
      1: .init(type: "groupapps.add", app: "todo", by: "Ana", ts: 1),
      2: .init(type: "groupapps.add", app: "bookmarks", by: "Bob", ts: 2),
    ])
    XCTAssertEqual(out, [GroupApps.Item(id: "bookmarks", by: "Bob", ts: 2)])
  }

  // Events at or below the snapshot horizon are already inside the seed —
  // refolding them must not double-apply (apps.js foldInto's `mid <= upTo`).
  func testSnapshotHorizonSkipsSeededEvents() {
    let seed = [GroupApps.Item(id: "todo", by: "Ana", ts: 1)]
    let out = fold(seed: seed, upTo: 10, [
      // A stale remove BELOW the horizon must not fold (the snapshot already
      // reflects whatever it did).
      9: .init(type: "groupapps.remove", app: "todo", by: "Ana", ts: 9),
      // A fresh add above it does.
      11: .init(type: "groupapps.add", app: "vault", by: "Bob", ts: 11),
    ])
    XCTAssertEqual(out, [GroupApps.Item(id: "todo", by: "Ana", ts: 1),
                         GroupApps.Item(id: "vault", by: "Bob", ts: 11)])
  }

  // Unknown app names fold into state (log convergence) but are filtered at
  // read time — the web's groupAppsFor rule, now the registry's known().
  @MainActor
  func testUnknownAppsStayInert() {
    let out = fold([1: .init(type: "groupapps.add", app: "evil-app", by: "Mallory", ts: 0)])
    XCTAssertEqual(out.count, 1)
    XCTAssertEqual(AppRegistry.shared(origin: "https://vector-tests.example").known(out), [])
  }

  // The chat projection — apps.js groupAppsApp.groupFeedMessage, word for word
  // (the group fold prefixes the actor's name onto action lines).
  func testChatProjection() {
    let add = AppChatProjection.project(.init(type: "groupapps.add", app: "todo"))
    XCTAssertEqual(add?.text, "added To-do to this chat")
    XCTAssertEqual(add?.action, true)
    let remove = AppChatProjection.project(.init(type: "groupapps.remove", app: "todo"))
    XCTAssertEqual(remove?.text, "removed To-do from this chat")
    XCTAssertEqual(remove?.action, true)
    let anonymous = AppChatProjection.project(.init(type: "groupapps.add"))
    XCTAssertEqual(anonymous?.text, "added an app to this chat")
  }

  // Group lines say where the item went — todo.js/remind.js chatMessage's
  // opts.group branch, mirrored word for word (the group vector in
  // test/event-vectors/todo.json pins the web side).
  func testGroupWordingSaysWhere() {
    let add = AppChatProjection.AppEvent(type: "todo.add", text: "buy milk")
    XCTAssertEqual(AppChatProjection.project(add)?.text, "added “buy milk”")
    XCTAssertEqual(AppChatProjection.project(add, group: true)?.text,
                   "added “buy milk” to the to-dos")
    var remind = AppChatProjection.AppEvent(type: "remind.add", text: "standup")
    remind.when = 1_700_000_000_000
    let personal = AppChatProjection.project(remind)?.text ?? ""
    let grouped = AppChatProjection.project(remind, group: true)?.text ?? ""
    XCTAssertTrue(personal.hasPrefix("set a reminder: “standup” — "), personal)
    XCTAssertTrue(grouped.hasPrefix("set a reminder: “standup” for "), grouped)
  }

  // A shared Reminders' fire speaks to everyone — remind.js chatMessage's
  // opts.group branch ("you asked me" would be wrong when another member set
  // it), threaded natively as project(_:group:).
  func testRemindFireWordingInGroups() {
    let e = AppChatProjection.AppEvent(type: "remind.fire", notice: .init(body: "standup"))
    XCTAssertEqual(AppChatProjection.project(e)?.text,
                   "You asked me to remind you: “standup”")
    XCTAssertEqual(AppChatProjection.project(e, group: true)?.text,
                   "Reminder: “standup”")
  }

  // The slot-"apps" snapshot decode: {states: {groupapps: {apps}}, upTo} —
  // tolerant of other apps' states sharing the blob.
  func testSnapshotParse() {
    let json = """
    {"states":{"todo":{"items":[]},"groupapps":{"apps":[{"id":"todo","by":"Ana","ts":1700000000000}]}},"upTo":42}
    """.data(using: .utf8)!
    let parsed = GroupApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 42)
    XCTAssertEqual(parsed?.seed, [GroupApps.Item(id: "todo", by: "Ana", ts: 1_700_000_000_000)])
  }

  func testSnapshotParseWithoutGroupApps() {
    let json = #"{"states":{"todo":{"items":[]}},"upTo":7}"#.data(using: .utf8)!
    let parsed = GroupApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 7)
    XCTAssertEqual(parsed?.seed, [])
  }

  // Snapshots written since the registry unification (apps.js installsApp)
  // hold the state under "installs" — and it wins over a stale legacy key
  // left in the same blob.
  func testSnapshotParseUnifiedInstallsKey() {
    let json = """
    {"states":{"installs":{"apps":[{"id":"vault","by":"Bob","ts":9}]},"groupapps":{"apps":[{"id":"todo","by":"Ana","ts":1}]}},"upTo":9}
    """.data(using: .utf8)!
    let parsed = GroupApps.parseSnapshot(json)
    XCTAssertEqual(parsed?.upTo, 9)
    XCTAssertEqual(parsed?.seed, [GroupApps.Item(id: "vault", by: "Bob", ts: 9)])
  }
}
