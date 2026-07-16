import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 The sign-in-a-new-device link contract (HomeLink ↔ home/web/static/
// homelink.js). The pinned vector matches home/test/homelink.test.mjs exactly:
// the web mints and this side consumes, so if either drifts, cross-device
// sign-in silently breaks. Fix the implementation, not the vector.
final class HomeLinkVectorTests: XCTestCase {
    static let vectorT = "3q2-7wABAgMEBQYHCAkKCw"
    static let vectorID = "Rl5H7GVa7lMJJGEJBa_Dcicj2o91NB_1v3iRLJ9RWpc"
    static let vectorClaimSecret = "CwihMd7RAoVw17X67gIQt2J-yOY4_m4D6MPYE9efGrs"
    static let vectorClaimHash = "6357a3edf8ad6b68422cbaf064d386d2e89ae374e2e1192bd421d0ded2f71048"

    func testPinnedVector() throws {
        let d = try HomeLink.derive(Self.vectorT)
        XCTAssertEqual(d.id, Self.vectorID)
        XCTAssertEqual(d.claimSecret, Self.vectorClaimSecret)
        XCTAssertEqual(d.claimHash, Self.vectorClaimHash)
    }

    func testPayloadRoundtrip() throws {
        let d = try HomeLink.derive(Self.vectorT)
        let payload = HomeLink.Payload(dek: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                                       credId: "cred-fixed")
        let wrapped = try HomeLink.sealPayload(payload, wrapKey: d.wrapKey)
        XCTAssertEqual(try HomeLink.openPayload(wrapped, wrapKey: d.wrapKey), payload)
    }

    func testPayloadOpensWhatTheWebSeals() throws {
        // Sealed by homelink.js sealLinkPayload under the vector T's wrapKey —
        // regenerate with home/test/homelink.test.mjs's fixture if the payload
        // shape ever changes. This is the mint(web)→consume(native) direction
        // the feature actually ships.
        let webWrapped = "M2z9b_mDlYPeTnn6AaO538SkpT3ScWyM74ytG1CLafcZgjTYNUfKLptLZHjevVPi" +
            "LGvFX9awHLAei5L24en_7Ppip844ErBXdbSAi2qq1Lw2VHFQo2CWopzozIO9_-rxjdty9od--T7Y0pVvWg"
        let d = try HomeLink.derive(Self.vectorT)
        let payload = try HomeLink.openPayload(webWrapped, wrapKey: d.wrapKey)
        XCTAssertEqual(payload.v, 1)
        XCTAssertEqual(payload.dek, "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        XCTAssertEqual(payload.credId, "cred-fixed")
    }

    func testWrongKeyNeverOpens() throws {
        let d = try HomeLink.derive(Self.vectorT)
        let other = try HomeLink.derive(HomeLink.randomSecret())
        let wrapped = try HomeLink.sealPayload(.init(dek: "x", credId: ""), wrapKey: d.wrapKey)
        XCTAssertThrowsError(try HomeLink.openPayload(wrapped, wrapKey: other.wrapKey))
    }

    func testFragmentCodec() {
        let t = Self.vectorT
        let frag = HomeLink.buildFragment(t)
        XCTAssertEqual(frag, "h1." + t)
        XCTAssertEqual(HomeLink.parse("https://home.example/link#" + frag), t)
        XCTAssertEqual(HomeLink.parse("#" + frag), t)
        XCTAssertEqual(HomeLink.parse(frag), t)
        XCTAssertEqual(HomeLink.parse("  " + frag + " \n"), t)
        // The custom-scheme handoff shape the /link page fires.
        XCTAssertEqual(HomeLink.parse("elevenmessenger://home-link#" + frag), t)

        XCTAssertNil(HomeLink.parse(""))
        XCTAssertNil(HomeLink.parse("https://home.example/link"))
        XCTAssertNil(HomeLink.parse("#e1.someInviteSecretHere22"), "an instance invite is not a home link")
        XCTAssertNil(HomeLink.parse("h1.too-short"))
        XCTAssertNil(HomeLink.parse("h1.has spaces in the secret!!"))
    }

    func testRandomSecretShape() {
        let t = HomeLink.randomSecret()
        XCTAssertEqual(t.count, 22)
        XCTAssertNotEqual(HomeLink.randomSecret(), t)
        XCTAssertNotNil(HomeLink.parse(HomeLink.buildFragment(t)))
    }
}
