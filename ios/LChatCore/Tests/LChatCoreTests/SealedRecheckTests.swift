import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 A session with no key only counts as locked once a saved list is known to
// exist (SealedRecheck). The store and the look at home are stand-ins here.
@MainActor
final class SealedRecheckTests: XCTestCase {
    private var stored: HomeSession?
    private var looks = 0

    private func recheck(_ look: @escaping (String) async throws -> HomeSync.AnchorLanding) -> SealedRecheck {
        SealedRecheck(load: { self.stored }, save: { self.stored = $0 },
                      look: { self.looks += 1; return try await look($0) })
    }

    private func freshSession(_ token: String) -> HomeSession {
        var s = HomeSession(token: token, credentialID: "", dek: SymmetricKey(size: .bits256))
        s.fresh = true
        return s
    }

    func testNothingSavedMakesTheKeyInsteadOfStayingLocked() async {
        stored = HomeSession(token: "t")
        let r = recheck { .fresh(self.freshSession($0)) }
        guard case .fresh = await r.run() else { return XCTFail("expected a fresh start") }
        XCTAssertNotNil(stored?.dek)
        XCTAssertEqual(stored?.fresh, true, "only a fresh session may write the first list")
        XCTAssertEqual(stored?.token, "t", "still the same sign-in")
    }

    func testAListThisDeviceCantOpenIsLocked() async {
        stored = HomeSession(token: "t")
        let r = recheck { .sealed(HomeSession(token: $0)) }
        let landing = await r.run()
        XCTAssertNil(landing)
        XCTAssertEqual(r.state, .locked)
        XCTAssertFalse(r.isDue)
        XCTAssertNil(stored?.dek)
    }

    func testAFailedLookOffersAnotherTryAndTheRetryWorks() async {
        stored = HomeSession(token: "t")
        var offline = true
        let r = recheck {
            if offline { throw HomeClientError.network }
            return .fresh(self.freshSession($0))
        }
        _ = await r.run()
        XCTAssertEqual(r.state, .failed)
        XCTAssertTrue(r.isDue)
        XCTAssertNil(stored?.dek, "a failed look never makes a key")
        offline = false
        _ = await r.run()
        XCTAssertNotNil(stored?.dek)
    }

    func testASignInThatLandsWhileLookingWins() async {
        stored = HomeSession(token: "old")
        let r = recheck { token in
            await MainActor.run { self.stored = HomeSession(token: "new") }
            return .fresh(self.freshSession(token))
        }
        let landing = await r.run()
        XCTAssertNil(landing)
        XCTAssertEqual(stored?.token, "new")
        XCTAssertNil(stored?.dek, "the old account's key never lands on the new sign-in")
        XCTAssertEqual(r.state, .unknown)
    }

    func testAnUnlockedOrSignedOutDeviceIsLeftAlone() async {
        let r = recheck { .fresh(self.freshSession($0)) }
        _ = await r.run()
        stored = freshSession("t")
        let key = stored?.dekB64
        _ = await r.run()
        XCTAssertEqual(looks, 0)
        XCTAssertEqual(stored?.dekB64, key)
    }

    func testASignInsOwnLookIsCarried() {
        let r = recheck { .sealed(HomeSession(token: $0)) }
        r.landed(nil)
        XCTAssertEqual(r.state, .failed)
        r.landed(.sealed(HomeSession(token: "t")))
        XCTAssertEqual(r.state, .locked)
        r.landed(.tokenOnly(HomeSession(token: "t")))
        XCTAssertEqual(r.state, .failed, "nothing saved, but no key kept: not locked")
        for s in [SealedRecheck.checkingLine, SealedRecheck.failedLine, SealedRecheck.tryAgain] {
            XCTAssertFalse(s.contains("—"), "no em dashes in UI copy")
        }
    }
}
