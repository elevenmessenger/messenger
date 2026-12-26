import XCTest
@testable import LChatCore

// 🤖 Who an access level's key is handed on to, and when.
final class LevelKeysTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32).base64urlEncodedString()

    private func rows(members: [String], have: [String], needs: [String: String]? = nil) throws -> [TierRow] {
        var row: [String: Any] = ["id": "gold", "members": members, "have": have]
        row["needs"] = needs
        return try JSONDecoder().decode([TierRow].self, from: JSONSerialization.data(withJSONObject: [row]))
    }
    private func said(_ due: [LevelKeys.Grant]) -> [String] { due.map { $0.user + ":" + $0.pub } }

    func testEveryoneWithoutACopyGetsOneOnce() throws {
        var k = LevelKeys()
        let r = try rows(members: ["me", "ben", "dara", "finn"], have: ["me"], needs: ["dara": "D"])
        let due = k.due(r, held: ["gold": key], people: ["ben": "B", "me": "M", "finn": ""])
        XCTAssertEqual(said(due), ["ben:B", "dara:D"], "Finn has no key to wrap it to yet")
        XCTAssertEqual(due.first?.key, Data(repeating: 7, count: 32))
        XCTAssertTrue(k.due(r, held: ["gold": key], people: ["ben": "B"]).isEmpty, "it's on its way")
        XCTAssertEqual(said(k.due(r, held: ["gold": key], people: ["ben": "B2"])), ["ben:B2"], "a new key needs a new copy")
    }

    func testItCanBeGivenAgain() throws {
        var k = LevelKeys()
        let r = try rows(members: ["me", "ben"], have: ["me"])
        let due = k.due(r, held: ["gold": key], people: ["ben": "B"])
        k.finished(due) // it got there and they were taken out and put back, or it never did
        XCTAssertEqual(said(k.due(r, held: ["gold": key], people: ["ben": "B"])), ["ben:B"])
    }

    func testNothingIsMadeOrGivenByWhoeverHasNoCopy() throws {
        var k = LevelKeys()
        XCTAssertTrue(k.due(try rows(members: ["ben"], have: []), held: [:], people: ["ben": "B"]).isEmpty)
        XCTAssertTrue(k.due(try rows(members: ["ben"], have: ["dara"]), held: ["other": key], people: ["ben": "B"]).isEmpty)
        XCTAssertTrue(k.due(try rows(members: ["ben"], have: ["me"]), held: ["gold": "short"], people: ["ben": "B"]).isEmpty)
    }

    func testSomeoneWhoIsntInItGetsNothing() throws {
        var k = LevelKeys()
        XCTAssertTrue(k.due(try rows(members: ["me"], have: ["me"], needs: ["eve": "E"]), held: ["gold": key], people: ["eve": "E"]).isEmpty)
    }
}
