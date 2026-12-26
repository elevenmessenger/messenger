import XCTest
@testable import LChatCore

// 🤖 When the native sign-up step "Make sure you can always get back in" is
// due (WayIn), matching the web's rules in home/test/wayin.test.mjs.
@MainActor
final class WayInTests: XCTestCase {
    private let dev = "device/AAAAAAAAAAAAAAAAAAAAAA", dev2 = "device/BBBBBBBBBBBBBBBBBBBBBB"
    private func anchor(_ kind: String, _ id: String) throws -> HomeClient.AnchorEntry {
        try JSONDecoder().decode(HomeClient.AnchorEntry.self, from: Data(#"{"kind":"\#(kind)","id":"\#(id)"}"#.utf8))
    }

    func testOnlyDeviceKeysOweAWayIn() throws {
        func needed(_ keys: [String: String], _ anchors: [HomeClient.AnchorEntry] = [], syncs: Bool = false) -> Bool {
            WayIn.judge(keys: keys, anchors: anchors, keySyncs: syncs).needed
        }
        XCTAssertTrue(needed([dev: "w"]))
        XCTAssertTrue(needed([dev: "w", dev2: "w"]), "two devices are still only devices")
        XCTAssertFalse(needed([dev: "w", "phrase/v1": "w"]))
        XCTAssertFalse(needed([dev: "w", "credA": "w"], [try anchor("passkey", "credA")]))
        XCTAssertTrue(needed([dev: "w", "credA": "w"]), "a removed passkey's leftover opens nothing")
        XCTAssertFalse(needed([dev: "w", "newkind/x": "w"]), "a newer build's kind counts")
        XCTAssertFalse(needed([:]))
        let apple = [try anchor("siwa", "a")]
        XCTAssertFalse(needed([dev: "w"], apple, syncs: true), "iCloud Keychain carries an Apple sign-in's key")
        XCTAssertTrue(needed([dev: "w"], apple), "not while the flag is off")
        XCTAssertTrue(needed([dev: "w"], [try anchor("email", "a")], syncs: true), "only Apple sign-ins sync")
    }

    func testOnlyANewSpaceOwesTheStep() {
        func list(_ urls: String...) -> [String: Any] { ["servers": urls.map { ["url": $0] }] }
        XCTAssertTrue(HomeSync.addsASpace(before: list("a"), after: list("a", "b")))
        XCTAssertFalse(HomeSync.addsASpace(before: list("a", "b"), after: list("b", "a")))
        XCTAssertFalse(HomeSync.addsASpace(before: list("a", "b"), after: list("a")))
        XCTAssertTrue(HomeSync.addsASpace(before: [:], after: list("a")))
    }

    func testTheStepStaysOwedUntilAKeyOrBothWarnings() async {
        var owed = true, answer: WayIn.Look?
        let w = WayIn(owed: { owed }, settle: { owed = false }, look: { answer })
        await w.check()
        XCTAssertEqual(w.step, .none, "home couldn't be reached")
        XCTAssertTrue(owed, "so it's asked next time")
        answer = .init(needed: true, devices: 1)
        await w.check()
        XCTAssertEqual(w.step, .ask)
        w.skip(); XCTAssertEqual(w.step, .skip)
        w.back(); XCTAssertEqual(w.step, .ask)
        w.skip(); w.skipAnyway(); XCTAssertEqual(w.step, .sure)
        XCTAssertTrue(owed)
        w.finish()
        XCTAssertFalse(owed)
        await w.check()
        XCTAssertEqual(w.step, .none)
    }

    func testAPhraseMadeElsewhereSettlesIt() async {
        var owed = true
        let w = WayIn(owed: { owed }, settle: { owed = false }, look: { .init(needed: false, devices: 2) })
        await w.check()
        XCTAssertEqual(w.step, .none)
        XCTAssertFalse(owed)
    }

    func testSigningOutTakesTheStepDown() async {
        let w = WayIn(owed: { true }, settle: {}, look: { .init(needed: true, devices: 2) })
        await w.check()
        XCTAssertTrue(w.manyDevices)
        w.sessionChanged(signedIn: false)
        XCTAssertEqual(w.step, .none)
    }

    func testTheWordsNameTheDeviceOrTheDevices() async {
        for id in ["skip.warn", "sure.warn", "fresh.1"] {
            XCTAssertFalse(LockoutCopy.t(id, ["device": "iPhone"]).contains("{"))
        }
        for id in ["skip.warn", "sure.warn"] {
            XCTAssertNotNil(LockoutCopy.strings[id + ".devices"])
        }
    }
}
