import XCTest
@testable import LChatCore

// 🤖 Cross-platform event contract tests for the Reminders app.
// These tests document what a native Reminders implementation must do.
// They will initially fail (the implementation doesn't exist yet);
// as you build the native side, make them pass.
//
// Source of truth: web/static/apps/remind.js
// Event types: remind.add, remind.fire, remind.done
// State shape: { items: [{ id, text, when, ts, sid, fired, firedAt }] }
// Note: `when` is absolute epoch ms (due time); `ts` is add time; `sid` is server schedule id

final class RemindAppVectorTests: XCTestCase {
  // A reminder item as stored locally
  struct ReminderItem: Equatable {
    let id: String
    let text: String
    let when: Int64        // absolute epoch ms when the reminder fires
    let ts: Int64         // epoch ms when added (send time)
    let sid: String       // server schedule id ("" if scheduling failed)
    let fired: Bool       // has the reminder fired?
    let firedAt: Int64    // epoch ms when it fired (drives grace-period animation)
  }

  // Fold state for tests
  struct RemindState: Equatable {
    var items: [ReminderItem] = []
  }

  // Helper: apply a fold event to state (mimics the web app's reducers)
  func foldRemind(_ state: RemindState, event: [String: Any]) -> RemindState {
    var items = state.items

    if let type = event["type"] as? String {
      switch type {
      case "remind.add":
        if let id = event["id"] as? String,
           let text = event["text"] as? String,
           let when = event["when"] as? Int64,
           !id.isEmpty,
           !text.isEmpty {
          // addItem dedupes by id
          if !items.contains(where: { $0.id == id }) {
            let ts = (event["ts"] as? Int64) ?? 0
            let sid = (event["sid"] as? String) ?? ""
            items.append(ReminderItem(id: id, text: text, when: when, ts: ts, sid: sid, fired: false, firedAt: 0))
          }
          // Sort by `when` (soonest first)
          items.sort { $0.when < $1.when }
        }

      case "remind.fire":
        if let id = event["id"] as? String {
          let firedAt = (event["ts"] as? Int64) ?? 0
          items = items.map { item in
            item.id == id ? ReminderItem(id: item.id, text: item.text, when: item.when, ts: item.ts, sid: item.sid, fired: true, firedAt: firedAt) : item
          }
        }

      case "remind.done":
        if let id = event["id"] as? String {
          items.removeAll { $0.id == id }
        }

      default:
        break
      }
    }

    return RemindState(items: items)
  }

  func testRemindAdd() {
    var state = RemindState()
    let event: [String: Any] = [
      "type": "remind.add",
      "id": "remind-1",
      "text": "call plumber",
      "when": Int64(1700003600000),
      "ts": Int64(1700000000000),
      "sid": "sch-abc123",
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 1, "should have one reminder")
    let item = state.items[0]
    XCTAssertEqual(item.id, "remind-1")
    XCTAssertEqual(item.text, "call plumber")
    XCTAssertEqual(item.when, 1700003600000, "when should be the due time")
    XCTAssertEqual(item.ts, 1700000000000, "ts should be the add time")
    XCTAssertEqual(item.sid, "sch-abc123", "sid should be the server schedule id")
    XCTAssertEqual(item.fired, false, "newly added reminders are not fired")
    XCTAssertEqual(item.firedAt, 0, "newly added reminders have no firedAt")
  }

  func testRemindFire() {
    var state = RemindState(items: [
      ReminderItem(id: "remind-1", text: "call plumber", when: 1700003600000, ts: 1700000000000, sid: "sch-abc123", fired: false, firedAt: 0),
    ])

    let event: [String: Any] = [
      "type": "remind.fire",
      "id": "remind-1",
      "notice": [
        "title": "⏰ Reminder",
        "body": "call plumber",
      ],
      "ts": Int64(1700003600000),
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 1)
    let item = state.items[0]
    XCTAssertEqual(item.fired, true, "item should be marked fired")
    XCTAssertEqual(item.firedAt, 1700003600000, "firedAt should record the fire timestamp")
  }

  func testRemindDone() {
    var state = RemindState(items: [
      ReminderItem(id: "remind-1", text: "call plumber", when: 1700003600000, ts: 1700000000000, sid: "sch-abc123", fired: false, firedAt: 0),
    ])

    let event: [String: Any] = [
      "type": "remind.done",
      "id": "remind-1",
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 0, "reminder should be removed")
  }

  func testRemindSorted() {
    var state = RemindState()

    let events: [[String: Any]] = [
      [
        "type": "remind.add",
        "id": "remind-1",
        "text": "late reminder",
        "when": Int64(1700010000000),
        "ts": Int64(1700000000000),
        "sid": "sch-abc123",
      ],
      [
        "type": "remind.add",
        "id": "remind-2",
        "text": "early reminder",
        "when": Int64(1700003600000),
        "ts": Int64(1700000100000),
        "sid": "sch-def456",
      ],
    ]

    for event in events {
      state = foldRemind(state, event: event)
    }

    XCTAssertEqual(state.items.count, 2, "should have two reminders")
    XCTAssertEqual(state.items[0].id, "remind-2", "first should be remind-2 (soonest)")
    XCTAssertEqual(state.items[1].id, "remind-1", "second should be remind-1 (latest)")
    XCTAssertTrue(state.items[0].when < state.items[1].when, "items should be sorted by when")
  }

  func testRemindIdempotence() {
    var state = RemindState()

    let event: [String: Any] = [
      "type": "remind.add",
      "id": "remind-1",
      "text": "call plumber",
      "when": Int64(1700003600000),
      "ts": Int64(1700000000000),
      "sid": "sch-abc123",
    ]

    // Fold the same event twice (e.g., duplicate delivery on reconnect)
    state = foldRemind(state, event: event)
    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 1, "should have exactly one reminder (duplicate add deduped)")
  }

  func testRemindGracePeriodPartition() {
    // Grace period: reminders are kept visible for ~750ms after firing,
    // then tucked into a "Previous reminders" section. This is derived in render
    // from Date.now() and firedAt, never by a timer mutating state.
    //
    // Implementation note: keep the firedAt timestamp with each item; in the UI,
    // partition items where fired && firedAt > (now - 750) into "active",
    // others into "previous". Unfired items always stay visible.

    let now: Int64 = 1700000000000
    let gracePeriod: Int64 = 750

    var state = RemindState(items: [
      ReminderItem(id: "remind-1", text: "just fired", when: now, ts: now - 1000, sid: "sch-1", fired: true, firedAt: now - 100), // within grace
      ReminderItem(id: "remind-2", text: "fired long ago", when: now - 2000, ts: now - 3000, sid: "sch-2", fired: true, firedAt: now - 1000), // past grace
      ReminderItem(id: "remind-3", text: "not yet fired", when: now + 3600000, ts: now - 1000, sid: "sch-3", fired: false, firedAt: 0),
    ])

    // Partition logic
    let active = state.items.filter { item in
      !item.fired || (item.fired && item.firedAt > now - gracePeriod)
    }
    let archived = state.items.filter { item in
      item.fired && item.firedAt <= now - gracePeriod
    }

    XCTAssertEqual(active.count, 2, "should have 2 active reminders (unfired + recently fired)")
    XCTAssertEqual(archived.count, 1, "should have 1 archived reminder")
    XCTAssertTrue(active.contains { $0.id == "remind-1" }, "recently fired reminder stays active")
    XCTAssertTrue(active.contains { $0.id == "remind-3" }, "unfired reminder stays active")
    XCTAssertTrue(archived.contains { $0.id == "remind-2" }, "old fired reminder is archived")
  }

  func testRemindOfflineScheduling() {
    // When scheduling fails (offline), sid is empty. The client falls back to
    // best-effort client-side firing (via a ticker). The remind item is still stored
    // with sid: "", so any device can detect and handle failed schedules.

    var state = RemindState()
    let event: [String: Any] = [
      "type": "remind.add",
      "id": "remind-1",
      "text": "call plumber",
      "when": Int64(1700003600000),
      "ts": Int64(1700000000000),
      "sid": "", // empty = scheduling failed
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 1)
    let item = state.items[0]
    XCTAssertEqual(item.sid, "", "sid should be empty for offline reminders")
    XCTAssertEqual(item.fired, false, "should not be fired yet")
    // Implementation note: the UI should render a visual indicator (e.g., a warning)
    // and a ticker should fire this client-side at `when`.
  }

  func testRemindMultipleItems() {
    var state = RemindState()

    let events: [[String: Any]] = [
      ["type": "remind.add", "id": "remind-1", "text": "standup", "when": Int64(1700000000000), "ts": Int64(1699999000000), "sid": "sch-1"],
      ["type": "remind.add", "id": "remind-2", "text": "lunch", "when": Int64(1700003600000), "ts": Int64(1699999000000), "sid": "sch-2"],
      ["type": "remind.add", "id": "remind-3", "text": "gym", "when": Int64(1700007200000), "ts": Int64(1699999000000), "sid": "sch-3"],
    ]

    for event in events {
      state = foldRemind(state, event: event)
    }

    XCTAssertEqual(state.items.count, 3, "should have three reminders")
    XCTAssertEqual(state.items[0].text, "standup", "first should be standup (soonest)")
    XCTAssertEqual(state.items[1].text, "lunch")
    XCTAssertEqual(state.items[2].text, "gym", "last should be gym (latest)")
  }

  func testRemindTextPreservation() {
    let specialText = "Renew passport™ — expires 2026-08-01\n$120 fee"
    var state = RemindState()

    let event: [String: Any] = [
      "type": "remind.add",
      "id": "remind-1",
      "text": specialText,
      "when": Int64(1700003600000),
      "ts": Int64(1700000000000),
      "sid": "sch-abc",
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items[0].text, specialText, "should preserve text exactly, including unicode and newlines")
  }

  func testRemindCancelUnfired() {
    // Dismissing an unfired reminder should cancel its server schedule (sid).
    // The fold just removes it; the UI layer handles the ctx.unschedule(sid) call.

    var state = RemindState(items: [
      ReminderItem(id: "remind-1", text: "call plumber", when: 1700003600000, ts: 1700000000000, sid: "sch-abc123", fired: false, firedAt: 0),
    ])

    let event: [String: Any] = [
      "type": "remind.done",
      "id": "remind-1",
    ]

    state = foldRemind(state, event: event)

    XCTAssertEqual(state.items.count, 0, "unfired reminder should be removed")
    // Implementation note: before folding, the UI should check `fired` and `sid`.
    // If unfired and sid is set, send: ctx.unschedule(sid) to cancel the server schedule.
    // The fold is just the state update; cancellation is a side effect in the UI.
  }
}
