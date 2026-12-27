import XCTest
@testable import LChatCore

// 🤖 Admin's update stream and the banners that lead to it. The cases are the
// web's too: test/event-vectors/admin.json, read from the source tree.
final class AdminNotesTests: XCTestCase {
  private struct File: Decodable {
    struct State: Decodable { var seen: [String]?; var skipped: [String]? }
    struct Line: Decodable, Equatable { let text: String; let action: Bool }
    struct Vector: Decodable {
      let name: String
      let initial_state: State?
      let expected_state_update: State
    }
    struct Posting: Decodable {
      let name: String
      let ids, seen, skipped, baseline, post: [String]
      let tapped: String
    }
    let vectors: [Vector]
    let posting: [Posting]
  }

  private static let data: Data = {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return try! Data(contentsOf: root.appending(path: "test/event-vectors/admin.json"))
  }()

  func testFoldsAndLinesMatchTheWeb() throws {
    let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.data) as? [String: Any])
    let events = try XCTUnwrap(raw["vectors"] as? [[String: Any]])
    for (v, r) in zip(try JSONDecoder().decode(File.self, from: Self.data).vectors, events) {
      let event = try JSONSerialization.data(withJSONObject: XCTUnwrap(r["event"]))
      var log = AdminNotes.Log(seen: v.initial_state?.seen ?? [], skipped: v.initial_state?.skipped ?? [])
      log.fold(try JSONDecoder().decode(AdminNotes.Event.self, from: event))
      XCTAssertEqual(log.seen, v.expected_state_update.seen, v.name)
      XCTAssertEqual(log.skipped, v.expected_state_update.skipped, v.name)
      guard let expected = r["expected_chat_projection"] else { continue }
      let line = AppChatProjection.project(try JSONDecoder().decode(AppChatProjection.AppEvent.self, from: event))
      XCTAssertEqual(line?.text, (expected as? [String: Any])?["text"] as? String, v.name)
      let button = (expected as? [String: Any])?["button"] as? [String: String]
      let mine = AdminChatLine(try JSONDecoder().decode(AppChatProjection.AppEvent.self, from: event))
      XCTAssertEqual(mine?.button, button?["label"], v.name)
      XCTAssertEqual(mine?.place, button.map { $0["topic"] == "reports" ? .topic(.reports) : .asking }, v.name)
      if let line { XCTAssertFalse(line.action, v.name); XCTAssertEqual(line.appID, "admin") }
    }
  }

  func testAButtonIsOnlyEverThisAppsOwn() throws {
    let key = try GroupKey(rawKey: Data(repeating: 7, count: 32))
    func shown(_ event: [String: Any]) throws -> MessagePayload? {
      ChatFeedModel.renderable(try key.encryptData(JSONSerialization.data(withJSONObject: event)), key: key)
    }
    let real = try XCTUnwrap(shown(["type": "admin.report", "n": 2]))
    XCTAssertEqual(real.adminLine?.button, "See the reports")
    XCTAssertEqual(try JSONDecoder().decode(MessagePayload.self, from: JSONEncoder().encode(real)).adminLine, real.adminLine, "kept with the message on this device")
    let made = try shown(["type": "chat", "text": "hello", "adminLine": ["about": "reports", "n": 2]] as [String: Any])
    XCTAssertEqual(made?.text, "hello")
    XCTAssertNil(made?.adminLine, "sent by somebody")

    XCTAssertEqual(AdminChatLine.place(from: try XCTUnwrap(real.adminLine?.url)), .topic(.reports))
    XCTAssertNil(AdminChatLine.place(from: URL(string: "https://example.com/reports")!))
    XCTAssertNil(AdminChatLine.place(from: URL(string: "lchat-admin:note")!))
  }

  func testANoteTwoDevicesPostedIsThereOnce() throws {
    func message(_ id: Int64, _ type: String, _ text: String) -> ChatFeedModel.Message {
      let raw = MessagePayload(type: "chat", text: text, adminLine: AdminChatLine(.init(type: type, text: text)))
      return .init(id: id, name: "Admin", text: text, mine: false, at: id, edited: false, raw: raw)
    }
    let line = "A new report is waiting."
    let all = [message(1, "admin.note", "Dots."), message(2, "admin.report", line), message(3, "admin.note", "Dots."), message(4, "admin.report", line)]
    XCTAssertEqual(AdminChatLine.once(all).map(\.id), [1, 2, 4], "two reports are two reports")
  }

  func testWhatGetsPostedMatchesTheWeb() throws {
    let cases = try JSONDecoder().decode(File.self, from: Self.data).posting
    XCTAssertFalse(cases.isEmpty)
    for c in cases {
      let todo = AdminNotes.toPost(c.ids, .init(seen: c.seen, skipped: c.skipped), from: c.tapped)
      XCTAssertEqual(todo.baseline, c.baseline, c.name)
      XCTAssertEqual(todo.post, c.post, c.name)
    }
  }

  // The same cases as changelogParagraphs in test/format.test.mjs.
  func testWords() {
    XCTAssertEqual(AdminNotes.words("🤖 Unread dots now sync across your devices."), "Unread dots now sync across your devices.")
    XCTAssertEqual(AdminNotes.words("👨 Hand-written note."), "Hand-written note.")
    XCTAssertEqual(AdminNotes.words("🤖 Your space can now keep itself up\nto date. Admins get a new\nUpdates section.\n\nUpdates take seconds."),
                   "Your space can now keep itself up to date. Admins get a new Updates section.\n\nUpdates take seconds.")
    XCTAssertEqual(AdminNotes.words("   "), "")
  }

  // MARK: banners

  private func space(_ name: String, token: String) -> SavedInstance {
    SavedInstance(origin: "https://\(token).example", deviceToken: token, screenName: "Sam", userPub: "", userPriv: "", groupName: name)
  }
  private func banner(_ title: String, _ more: [String: Any] = [:]) -> AdminBanner? {
    AdminBanner(title: title, userInfo: more.merging(["changelog": true]) { $1 })
  }

  func testTheSpaceTheBannerCameFrom() {
    let a = space("Choir", token: "tok-a"), b = space("Choir", token: "tok-b"), c = space("Rowing", token: "tok-c")
    let all = [a, b, c]
    // internal/tokens Hash("tok-b"), its first 16 characters.
    let from = banner("What's new in Choir", ["space": AdminBanner.mark("tok-b"), "kind": "notes"])
    XCTAssertEqual(from?.space(in: all, open: a), b)
    XCTAssertEqual(AdminBanner.mark("tok-b"), "efa1cd32d437a4dd") // internal/apns SpaceMark says the same
    // The title doesn't name the space, so the mark alone decides, even with a
    // space of that very name. No space here has the mark: stay put.
    let eleven = space("Eleven", token: "tok-d")
    let named = banner("What's new in Eleven", ["space": AdminBanner.mark("tok-b"), "kind": "notes"])
    XCTAssertEqual(named?.space(in: all + [eleven], open: a), b)
    XCTAssertEqual(named?.isNotes, true)
    XCTAssertEqual(banner("What's new in Eleven", ["space": "0000", "kind": "notes"])?.space(in: all, open: a), a)
    // An older space sends no mark: its name will do, if only one has it.
    XCTAssertEqual(banner("What's new in Rowing")?.space(in: all, open: a), c)
    XCTAssertEqual(banner("What's new in Choir")?.space(in: all, open: c), c, "two have that name, so it stays put")
    XCTAssertEqual(banner("New report in Rowing")?.space(in: all, open: a), a)
    XCTAssertNil(banner("What's new in Rowing")?.space(in: [], open: nil))
  }

  func testThePageABannerIsAbout() {
    XCTAssertEqual(banner("New report in Choir", ["kind": "report"])?.page, .topic(.reports))
    XCTAssertEqual(banner("Someone asked to join Choir", ["kind": "join"])?.page, .topic(.invites))
    XCTAssertEqual(banner("Server update", ["kind": "release"])?.page, .home)
    XCTAssertEqual(banner("New report in Choir")?.page, .home, "from an older space")
    XCTAssertNil(banner("What's new in Choir", ["kind": "notes"])?.page)
  }

  func testOnlyReleaseNotesOpenTheChat() {
    XCTAssertEqual(banner("What's new in Choir", ["kind": "notes"])?.isNotes, true)
    XCTAssertEqual(banner("What's new in Choir", ["kind": "report"])?.isNotes, false)
    XCTAssertEqual(banner("New report in Choir", ["kind": "report"])?.isNotes, false)
    XCTAssertEqual(banner("What's new in Choir")?.isNotes, true, "from an older space")
    XCTAssertEqual(banner("Someone asked to join Choir")?.isNotes, false, "from an older space")
    XCTAssertNil(AdminBanner(title: "What's new in Choir", userInfo: ["thread": "t"]))
  }
}
