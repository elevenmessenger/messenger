import XCTest
@testable import LChatCore

// 🤖 The saved-spaces list helpers, ported from home/test/serverlist.test.mjs so
// the native rail sorts a member's spaces exactly like the home page (same star
// + independent-sort contract).
final class HomeVaultTests: XCTestCase {
    private func srv(_ url: String, starred: Bool? = nil, name: String? = nil) -> HomeVault.Server {
        HomeVault.Server(url: url, name: name, starred: starred,
                         credentials: .init(token: "t", userPub: "p", userPriv: "k", name: nil))
    }
    private func urls(_ list: [HomeVault.Server]) -> [String] { list.map(\.url) }

    func testPartitionKeepsArrayOrder() {
        let servers = [srv("a", starred: true), srv("b"), srv("c", starred: true), srv("d")]
        let (starred, others) = HomeVault.partition(servers)
        XCTAssertEqual(urls(starred), ["a", "c"])
        XCTAssertEqual(urls(others), ["b", "d"])
    }

    func testPartitionToleratesEmpty() {
        let (s, o) = HomeVault.partition([])
        XCTAssertTrue(s.isEmpty && o.isEmpty)
    }

    func testToggleStarAddsThenRemovesWithoutMutating() {
        let servers = [srv("a"), srv("b")]
        let on = HomeVault.toggleStar(servers, url: "a")
        XCTAssertEqual(on.first(where: { $0.url == "a" })?.starred, true)
        XCTAssertNil(servers[0].starred, "input must be untouched")
        let off = HomeVault.toggleStar(on, url: "a")
        XCTAssertNil(off.first(where: { $0.url == "a" })?.starred, "unstarred entry carries no flag")
    }

    func testStarringSendsToEndOfStarred() {
        let servers = [srv("x", starred: true), srv("y", starred: true), srv("a"), srv("b"), srv("c")]
        let (starred, others) = HomeVault.partition(HomeVault.toggleStar(servers, url: "b"))
        XCTAssertEqual(urls(starred), ["x", "y", "b"])
        XCTAssertEqual(urls(others), ["a", "c"])
    }

    func testUnstarringSendsToTopOfRest() {
        let servers = [srv("x", starred: true), srv("y", starred: true), srv("a"), srv("b")]
        let (starred, others) = HomeVault.partition(HomeVault.toggleStar(servers, url: "x"))
        XCTAssertEqual(urls(starred), ["y"])
        XCTAssertEqual(urls(others), ["x", "a", "b"])
    }

    func testToggleStarUnknownUrlUnchanged() {
        let servers = [srv("a", name: "A")]
        XCTAssertEqual(HomeVault.toggleStar(servers, url: "zzz"), servers)
    }

    func testMoveInGroupStaysWithinGroup() {
        // starred: [a, c]  others: [b, d]  — move 'a' down swaps with 'c', not 'b'.
        let servers = [srv("a", starred: true), srv("b"), srv("c", starred: true), srv("d")]
        let moved = HomeVault.moveInGroup(servers, url: "a", dir: 1)
        let (starred, others) = HomeVault.partition(moved)
        XCTAssertEqual(urls(starred), ["c", "a"])
        XCTAssertEqual(urls(others), ["b", "d"])
    }

    func testMoveInGroupAtEndIsNoOp() {
        let servers = [srv("a", starred: true), srv("b")]
        XCTAssertEqual(HomeVault.moveInGroup(servers, url: "a", dir: -1), servers)
    }

    func testOrderByUrlPreservesEntriesAndTailsUnknowns() {
        let servers = [srv("a", starred: true), srv("b"), srv("c")]
        let out = HomeVault.order(servers, urlsInOrder: ["c", "a"]) // b not listed → tails
        XCTAssertEqual(urls(out), ["c", "a", "b"])
        XCTAssertEqual(out.first(where: { $0.url == "a" })?.starred, true, "flag preserved")
    }

    // `starred: nil` must serialise as an ABSENT key (like the web's drop), not
    // `"starred": null` — otherwise the two impls' blobs would diverge.
    func testNilStarredOmittedFromJSON() throws {
        let json = try JSONEncoder().encode(srv("a"))
        let s = String(data: json, encoding: .utf8)!
        XCTAssertFalse(s.contains("starred"), "nil starred must not appear in JSON")
        let jsonOn = try JSONEncoder().encode(srv("a", starred: true))
        XCTAssertTrue(String(data: jsonOn, encoding: .utf8)!.contains("\"starred\":true"))
    }
}
