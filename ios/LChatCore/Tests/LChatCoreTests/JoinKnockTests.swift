import XCTest
@testable import LChatCore

// 🤖 Open join links natively (JoinKnock): the link grammar is pinned to the
// web's knock.js parseJoinLinkFragment, and the intro must open with the
// admin's key exactly as the web Admin app opens it (openSealed).
final class JoinKnockTests: XCTestCase {
    let L = "AbCdEfGhIjKlMnOp_-12"

    func testParsesAskLink() {
        let a = parseAskLink("https://cnz.11ch.at/ask#l=\(L)~abcdefgh234")
        XCTAssertEqual(a, AskLink(origin: "https://cnz.11ch.at", linkID: L, brandingKey: "abcdefgh234"))
        // No branding key, a port, and surrounding whitespace.
        let b = parseAskLink("  http://127.0.0.1:8091/ask#l=\(L)\n")
        XCTAssertEqual(b?.origin, "http://127.0.0.1:8091")
        XCTAssertEqual(b?.brandingKey, "")
        // A malformed branding key is dropped, not fatal (knock.js does the same).
        XCTAssertEqual(parseAskLink("https://x.11ch.at/ask#l=\(L)~NOT_BASE32")?.brandingKey, "")
    }

    func testRejectsWhatIsntAnAskLink() {
        for bad in [
            "https://x.11ch.at/ask",                      // no fragment
            "https://x.11ch.at/ask#l=short",              // handle too short
            "https://x.11ch.at/join/join#l=\(L)",         // wrong path
            "https://x.11ch.at/l/abc#l=\(L)",             // a message permalink
            "ftp://x.11ch.at/ask#l=\(L)",
            "https://u:p@x.11ch.at/ask#l=\(L)",
            "https://x.11ch.at/ask#k=\(L)",
            "not a link",
        ] {
            XCTAssertNil(parseAskLink(bad), bad)
        }
    }

    func testAskLinksPassTheSharedGates() {
        let link = "https://cnz.11ch.at/ask#l=\(L)"
        XCTAssertEqual(linkOrigin(link), "https://cnz.11ch.at")
        XCTAssertEqual(pendingInviteLink(fromOpenedURL: URL(string: link)!), link)
        XCTAssertEqual(InviteLinkInput.check(link), .valid(link))
        XCTAssertEqual(InviteLinkInput.check("https://cnz.11ch.at/ask"), .invalid(.missingSecret))
        let inst = SavedInstance(origin: "https://cnz.11ch.at", deviceToken: "t", screenName: "Sam",
                                 userPub: "p", userPriv: "q")
        XCTAssertEqual(savedInstance(forInviteLink: link, in: [inst])?.id, inst.id)
        // The one-time invite path still answers first.
        XCTAssertNil(parseAskLink("https://cnz.11ch.at/join/join#e1.abc"))
    }

    func testPollDelayEasesOff() {
        XCTAssertEqual(JoinKnock.pollDelay(elapsed: 0), 4)
        XCTAssertEqual(JoinKnock.pollDelay(elapsed: 5 * 60), 15)
        XCTAssertEqual(JoinKnock.pollDelay(elapsed: 3 * 60 * 60), 60)
    }

    func testParkedRequestsOutliveNothingPastTheServer() {
        let now = 1_000_000_000.0
        func p(_ token: String, age: Double) -> PendingKnock {
            PendingKnock(origin: "https://x", linkID: L, token: token, pub: "p", priv: "q", name: "Sam", at: now - age)
        }
        let kept = JoinKnock.live([p("fresh", age: 60), p("old", age: 31 * 24 * 3600)], now: now)
        XCTAssertEqual(kept.map(\.token), ["fresh"])
    }

    func testIntroOpensWithTheAdminsKey() throws {
        let admin = ECIES.generateUserKeypair()
        let blobs = try JoinKnock.sealIntros(
            name: String(repeating: "n", count: 40), note: "from the running club",
            admins: [.init(user_id: "u-admin", public_key: admin.pub)])
        XCTAssertEqual(blobs.count, 1)
        XCTAssertEqual(blobs[0]["admin_id"], "u-admin")
        let opened = try ECIES.open(sealedB64: blobs[0]["blob"]!, privPkcs8B64: admin.priv)
        let intro = try JSONSerialization.jsonObject(with: opened) as? [String: Any]
        XCTAssertEqual(intro?["v"] as? Int, 1)
        XCTAssertEqual((intro?["name"] as? String)?.count, 32) // capped like the web
        XCTAssertEqual(intro?["note"] as? String, "from the running club")
    }

    func testCopyFollowsTheMode() {
        XCTAssertEqual(JoinKnockCopy.title(mode: .auto, spaceName: "Runners"), "Join Runners")
        XCTAssertEqual(JoinKnockCopy.title(mode: .ask, spaceName: "Runners"), "Ask to join Runners")
        XCTAssertEqual(JoinKnockCopy.title(mode: .full, spaceName: ""), "Ask to join")
        XCTAssertEqual(JoinKnockCopy.send(mode: .auto), "Join")
        XCTAssertEqual(JoinKnockCopy.send(mode: .ask), "Send request")
        XCTAssertFalse(JoinKnockCopy.wantsNote(.auto))
        XCTAssertTrue(JoinKnockCopy.wantsNote(.full))
        XCTAssertTrue(JoinKnockCopy.closed(reason: "expired").hasPrefix("This link has expired"))
        XCTAssertTrue(JoinKnockCopy.closed(reason: "whatever").hasPrefix("This link isn't taking requests"))
        // The UI copy rules: no em dashes in anything a member reads.
        for s in [JoinKnockCopy.waitingBody, JoinKnockCopy.body(mode: .ask), JoinKnockCopy.body(mode: .auto),
                  JoinKnockCopy.body(mode: .full), JoinKnockCopy.expired, JoinKnockCopy.declined] {
            XCTAssertFalse(s.contains("—"), s)
        }
    }
}
