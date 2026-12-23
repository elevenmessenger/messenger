import CryptoKit
import XCTest
@testable import LChatCore

// 🤖 A passkey that signs in and doesn't open the saved list (PasskeyOpening).
final class PasskeyOpeningTests: XCTestCase {
    private let prf = Data(repeating: 1, count: 32), other = Data(repeating: 2, count: 32)

    private func list() throws -> Data {
        try HomeVault.sealFresh(HomeVault.Contents(v: 1, servers: []), credentialID: "mine", prf: prf).bytes
    }

    func testItsOwnKeyOpensTheList() throws {
        guard case .opened(let contents, let dek) = try HomeVault.openWithPasskey(list(), credentialID: "mine", prf: prf)
        else { return XCTFail("didn't open") }
        XCTAssertEqual(contents.servers.count, 0)
        XCTAssertEqual(dek.bitCount, 256)
    }

    func testNoKeyAndTheWrongKeyAreToldApart() throws {
        guard case .noKey = try HomeVault.openWithPasskey(list(), credentialID: "new", prf: prf) else { return XCTFail("noKey") }
        guard case .wrongKey = try HomeVault.openWithPasskey(list(), credentialID: "mine", prf: other) else { return XCTFail("wrongKey") }
    }

    func testAKeyThatIsntOneIsTheWrongKeyNotAnError() throws {
        let dek = HomeCrypto.generateDEK()
        let bytes = try HomeCrypto.sealBlob(objJSON: Data("{}".utf8), dek: dek, keys: ["mine": "x"])
        guard case .wrongKey = try HomeVault.openWithPasskey(bytes, credentialID: "mine", prf: prf) else { return XCTFail("wrongKey") }
    }

    func testAListNobodyCanReadIsStillAnError() {
        XCTAssertThrowsError(try HomeVault.openWithPasskey(Data("nonsense".utf8), credentialID: "mine", prf: prf))
    }

    func testOnlySomeoneSignedOutTakesTheNewSignIn() {
        let locked = HomeSession(token: "a")
        let open = HomeSession(token: "a", credentialID: "", dek: HomeCrypto.generateDEK())
        XCTAssertTrue(LockedOut.signsIn(over: nil, expired: false))
        XCTAssertTrue(LockedOut.signsIn(over: locked, expired: true), "home ended the one it had")
        XCTAssertFalse(LockedOut.signsIn(over: locked, expired: false), "it may be another account's passkey")
        XCTAssertFalse(LockedOut.signsIn(over: open, expired: false))
        XCTAssertFalse(LockedOut.signsIn(over: open, expired: true), "never trades an open list for a locked one")
    }

    func testATriedPasskeyCountsOnlyForAListThatHasIt() {
        defer { LockedOut.forgetTriedPasskeys() }
        LockedOut.notePasskeyTried("tried-here", .wrongKey)
        XCTAssertEqual(LockedOut.passkeyTried(keys: ["tried-here": "w", "device/x": "w"], anchors: nil), .wrongKey)
        XCTAssertNil(LockedOut.passkeyTried(keys: ["another": "w"], anchors: []))
        XCTAssertNil(LockedOut.passkeyTried(keys: nil, anchors: []))
    }

    func testOneThatOnlySignsInCountsOnlyOnItsOwnAccount() {
        defer { LockedOut.forgetTriedPasskeys() }
        LockedOut.notePasskeyTried("signs-in", .noKey)
        let mine = [HomeClient.AnchorEntry(kind: "passkey", id: "signs-in")]
        XCTAssertEqual(LockedOut.passkeyTried(keys: ["device/x": "w"], anchors: mine), .noKey)
        XCTAssertNil(LockedOut.passkeyTried(keys: ["device/x": "w", "signs-in": "w"], anchors: mine), "it has a key by now")
        XCTAssertNil(LockedOut.passkeyTried(keys: ["device/x": "w"], anchors: []), "another account's")
        XCTAssertNil(LockedOut.passkeyTried(keys: ["device/x": "w"], anchors: nil), "not known whose")
    }

    func testTheSheetSaysTriedOnlyWhenEveryKeyWas() {
        let anchors = ["a", "b"].map { HomeClient.AnchorEntry(kind: "passkey", id: $0) }
        let keys = ["a": "w", "b": "w"]
        XCTAssertFalse(LockedOut.waysBack(keys: keys, anchors: anchors, tried: ["a"]).tried)
        XCTAssertTrue(LockedOut.waysBack(keys: keys, anchors: anchors, tried: ["a", "b"]).tried)
        XCTAssertTrue(LockedOut.waysBack(keys: keys, anchors: [anchors[0]], tried: ["a"]).tried, "a removed one opens nothing")
        XCTAssertFalse(LockedOut.waysBack(keys: ["device/x": "w"], anchors: [], tried: []).tried)
    }
}
