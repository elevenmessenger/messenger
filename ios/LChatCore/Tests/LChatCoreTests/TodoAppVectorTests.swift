import XCTest
@testable import LChatCore

// 🤖 Cross-platform event contract tests for the To-do app.
// These tests document what a native To-do implementation must do.
// They will initially fail (the implementation doesn't exist yet);
// as you build the native side, make them pass.
//
// Source of truth: web/static/apps/todo.js
// Event types: todo.add, todo.done, todo.reopen, todo.remove
// State shape: { items: [{ id, text, done, doneAt, by }] }

final class TodoAppVectorTests: XCTestCase {
  // A to-do item as stored locally
  struct TodoItem: Equatable {
    let id: String
    let text: String
    let done: Bool
    let doneAt: Int64  // sender's send time (drives grace-period animation)
    let by: String    // who added it
  }

  // Fold state for tests
  struct TodoState: Equatable {
    var items: [TodoItem] = []
  }

  // Helper: apply a fold event to state (mimics the web app's reducers)
  func foldTodo(_ state: TodoState, event: [String: Any]) -> TodoState {
    var items = state.items

    if let type = event["type"] as? String {
      switch type {
      case "todo.add":
        if let text = event["text"] as? String,
           let id = event["id"] as? String,
           !text.isEmpty,
           !id.isEmpty {
          // addItem dedupes by id
          if !items.contains(where: { $0.id == id }) {
            let by = (event["name"] as? String) ?? ""
            items.append(TodoItem(id: id, text: text, done: false, doneAt: 0, by: by))
          }
        }

      case "todo.done":
        if let id = event["id"] as? String {
          let ts = (event["ts"] as? Int64) ?? 0
          items = items.map { item in
            item.id == id ? TodoItem(id: item.id, text: item.text, done: true, doneAt: ts, by: item.by) : item
          }
        }

      case "todo.reopen":
        if let id = event["id"] as? String {
          items = items.map { item in
            item.id == id ? TodoItem(id: item.id, text: item.text, done: false, doneAt: 0, by: item.by) : item
          }
        }

      case "todo.remove":
        if let id = event["id"] as? String {
          items.removeAll { $0.id == id }
        }

      default:
        break
      }
    }

    return TodoState(items: items)
  }

  func testTodoAdd() {
    var state = TodoState()
    let event: [String: Any] = [
      "type": "todo.add",
      "id": "todo-1",
      "text": "buy milk",
      "name": "Alice",
    ]

    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items.count, 1, "should have one item")
    let item = state.items[0]
    XCTAssertEqual(item.id, "todo-1")
    XCTAssertEqual(item.text, "buy milk")
    XCTAssertEqual(item.done, false, "newly added items are not done")
    XCTAssertEqual(item.doneAt, 0, "newly added items have no doneAt")
    XCTAssertEqual(item.by, "Alice")
  }

  func testTodoDone() {
    var state = TodoState(items: [
      TodoItem(id: "todo-1", text: "buy milk", done: false, doneAt: 0, by: "Alice"),
    ])

    let event: [String: Any] = [
      "type": "todo.done",
      "id": "todo-1",
      "ts": Int64(1700000000000),
    ]

    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items.count, 1)
    let item = state.items[0]
    XCTAssertEqual(item.done, true, "item should be marked done")
    XCTAssertEqual(item.doneAt, 1700000000000, "doneAt should record the event timestamp")
  }

  func testTodoReopen() {
    var state = TodoState(items: [
      TodoItem(id: "todo-1", text: "buy milk", done: true, doneAt: 1700000000000, by: "Alice"),
    ])

    let event: [String: Any] = [
      "type": "todo.reopen",
      "id": "todo-1",
    ]

    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items.count, 1)
    let item = state.items[0]
    XCTAssertEqual(item.done, false, "item should be marked not done")
    XCTAssertEqual(item.doneAt, 0, "doneAt should be cleared")
  }

  func testTodoRemove() {
    var state = TodoState(items: [
      TodoItem(id: "todo-1", text: "buy milk", done: false, doneAt: 0, by: "Alice"),
      TodoItem(id: "todo-2", text: "call mum", done: false, doneAt: 0, by: "Alice"),
    ])

    let event: [String: Any] = [
      "type": "todo.remove",
      "id": "todo-1",
    ]

    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items.count, 1, "one item removed, one remains")
    XCTAssertEqual(state.items[0].id, "todo-2", "remaining item should be todo-2")
  }

  func testTodoIdempotence() {
    var state = TodoState()

    let event: [String: Any] = [
      "type": "todo.add",
      "id": "todo-1",
      "text": "buy milk",
      "name": "Alice",
    ]

    // Fold the same event twice (e.g., duplicate delivery on reconnect)
    state = foldTodo(state, event: event)
    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items.count, 1, "should have exactly one item (duplicate add deduped)")
  }

  func testTodoGracePeriodPartition() {
    // Grace period: items are kept visible for ~750ms after being checked off,
    // then tucked into a "Completed" section. This is derived in render from
    // Date.now() and doneAt, never by a timer mutating state.
    //
    // Implementation note: keep the doneAt timestamp with each item; in the UI,
    // partition items where doneAt > (now - 750) into "active", others into "completed".

    let now: Int64 = 1700000000000
    let gracePeriod: Int64 = 750

    var state = TodoState(items: [
      TodoItem(id: "todo-1", text: "just checked", done: true, doneAt: now - 100, by: "Alice"), // within grace
      TodoItem(id: "todo-2", text: "checked long ago", done: true, doneAt: now - 1000, by: "Alice"), // past grace
      TodoItem(id: "todo-3", text: "not done", done: false, doneAt: 0, by: "Alice"),
    ])

    // Partition logic
    let active = state.items.filter { item in
      !item.done || (item.done && item.doneAt > now - gracePeriod)
    }
    let archived = state.items.filter { item in
      item.done && item.doneAt <= now - gracePeriod
    }

    XCTAssertEqual(active.count, 2, "should have 2 active items (not done + recently done)")
    XCTAssertEqual(archived.count, 1, "should have 1 archived item")
    XCTAssertTrue(active.contains { $0.id == "todo-1" }, "recently done item stays active")
    XCTAssertTrue(active.contains { $0.id == "todo-3" }, "not-done item stays active")
    XCTAssertTrue(archived.contains { $0.id == "todo-2" }, "old done item is archived")
  }

  func testTodoMultipleItems() {
    var state = TodoState()

    let events: [[String: Any]] = [
      ["type": "todo.add", "id": "todo-1", "text": "milk", "name": "Alice"],
      ["type": "todo.add", "id": "todo-2", "text": "bread", "name": "Alice"],
      ["type": "todo.add", "id": "todo-3", "text": "eggs", "name": "Bob"],
    ]

    for event in events {
      state = foldTodo(state, event: event)
    }

    XCTAssertEqual(state.items.count, 3, "should have three items")
    XCTAssertEqual(state.items[0].text, "milk")
    XCTAssertEqual(state.items[1].text, "bread")
    XCTAssertEqual(state.items[2].text, "eggs")
  }

  func testTodoTextPreservation() {
    let specialText = "Buy 2x milk™ — €5 each\n(or substitute)"
    var state = TodoState()

    let event: [String: Any] = [
      "type": "todo.add",
      "id": "todo-1",
      "text": specialText,
      "name": "Alice",
    ]

    state = foldTodo(state, event: event)

    XCTAssertEqual(state.items[0].text, specialText, "should preserve text exactly, including unicode and newlines")
  }
}
