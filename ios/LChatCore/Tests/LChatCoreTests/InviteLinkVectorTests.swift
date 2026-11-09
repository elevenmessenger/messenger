import Foundation
import XCTest
@testable import LChatCore

// 🤖 Invite-link shapes (docs/short-links.md), read from the SOURCE TREE — the
// same test/invite-links.vectors.json the web (test/invite.test.mjs) and Go
// (shortlinks_test.go, internal/client) run. A failure means the apps parse
// or build a link differently from the web; fix the drift, not the vector.
final class InviteLinkVectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "test/invite-links.vectors.json")
    }

    private func root() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func cases(_ key: String) throws -> [[String: Any]] {
        try XCTUnwrap(try root()[key] as? [[String: Any]], "vector file has no \(key)")
    }

    func testApexListMatches() throws {
        XCTAssertEqual(try root()["apexes"] as? [String], shortLinkApexes)
    }

    func testShortBase() throws {
        for c in try cases("short_base") {
            let origin = try XCTUnwrap(c["origin"] as? String)
            XCTAssertEqual(shortInviteBase(origin: origin), c["base"] as? String, origin)
        }
    }

    func testParse() throws {
        for c in try cases("parse") {
            let link = try XCTUnwrap(c["link"] as? String)
            let parsed = parseJoinLink(link)
            if c["invalid"] as? Bool == true {
                XCTAssertNil(parsed, "should reject \(link)")
                continue
            }
            let p = try XCTUnwrap(parsed, "should parse \(link)")
            XCTAssertEqual(p.origin, c["origin"] as? String, link)
            XCTAssertEqual(p.joinURL.absoluteString, c["join_url"] as? String, link)
            // The universal-link gate accepts exactly what parses.
            XCTAssertNotNil(pendingInviteLink(fromOpenedURL: try XCTUnwrap(URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)))), link)
        }
    }

    func testBuild() throws {
        for c in try cases("build") {
            let link = buildInviteLink(origin: try XCTUnwrap(c["origin"] as? String),
                                       shortLinks: c["short_links"] as? Bool ?? false,
                                       t: try XCTUnwrap(c["T"] as? String),
                                       name: c["name"] as? String ?? "",
                                       b: c["b"] as? String ?? "",
                                       hintsSealed: c["hints_sealed"] as? Bool ?? false)
            XCTAssertEqual(link, c["link"] as? String)
            // Whatever was built parses back to the same space and secret.
            let p = try XCTUnwrap(parseJoinLink(link), link)
            XCTAssertEqual(p.origin, c["origin"] as? String)
            XCTAssertEqual(SpaceClaim.inviteSecret(fromFragment: p.joinURL.fragment ?? ""), c["T"] as? String)
        }
    }

    /// The app's own confirm sheets key off the expanded origin, so a short
    /// link for a space this device already holds finds it.
    func testShortLinkFindsTheSavedSpace() {
        let a = SavedInstance(origin: "https://cnz.11ch.at", deviceToken: "t", screenName: "A", userPub: "p", userPriv: "q")
        XCTAssertEqual(savedInstance(forInviteLink: "https://11ch.at/cnz#e1.T", in: [a])?.id, a.id)
    }
}
