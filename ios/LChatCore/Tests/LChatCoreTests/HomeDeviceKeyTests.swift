import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 The native device key (HomeDeviceKey) and the vault edits around it
// (HomeDeviceSync), held to the SAME home/test/vault-keys.vectors.json the
// web's devicekey.test.mjs runs: entry naming, the DEK check value, the
// substitution refusal, and — the contract every writer keeps — that adding
// this device's wrap round-trips every entry and field it doesn't own.
final class HomeDeviceKeyTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "home/test/vault-keys.vectors.json")
    }

    private func root() throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.url)) as? [String: Any])
    }

    private func fixture() throws -> [String: Any] {
        try XCTUnwrap(try root()["fixture"] as? [String: Any])
    }

    private func str(_ f: [String: Any], _ k: String) throws -> String {
        try XCTUnwrap(f[k] as? String, "fixture.\(k) missing")
    }

    private func dek(_ f: [String: Any]) throws -> SymmetricKey {
        SymmetricKey(data: try XCTUnwrap(Data(base64urlEncoded: try str(f, "dekRaw"))))
    }

    /// The vector's browser device, as a HomeDeviceKey (trusting `checks`).
    private func vectorDevice(_ f: [String: Any], checks: [String]) throws -> HomeDeviceKey {
        HomeDeviceKey.fixture(id: try str(f, "deviceId"), privPkcs8B64: try str(f, "devicePrivPkcs8"),
                              pub: try str(f, "devicePub"), label: "Safari on Mac", checks: checks)
    }

    /// A fresh app device (a key the vector has never seen).
    private func newDevice(checks: [String] = []) -> HomeDeviceKey {
        let priv = P256.KeyAgreement.PrivateKey()
        return HomeDeviceKey.fixture(id: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64urlEncodedString(),
                                     privPkcs8B64: priv.derRepresentation.base64urlEncodedString(),
                                     pub: priv.publicKey.x963Representation.base64urlEncodedString(),
                                     label: "Eleven on iPhone", checks: checks)
    }

    // ---- the pure contract ----------------------------------------------------

    func testClassifyRowsMatchTheVector() throws {
        let rows = try XCTUnwrap(try root()["classify"] as? [[String: String]])
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let name = try XCTUnwrap(row["name"])
            XCTAssertEqual(HomeDeviceKey.kind(of: name).rawValue, row["kind"], name)
            XCTAssertEqual(HomeDeviceKey.deviceID(of: name), row["id"], name)
        }
    }

    func testDEKCheckMatchesTheWeb() throws {
        let f = try fixture()
        XCTAssertEqual(HomeDeviceKey.dekCheck(try dek(f)), try str(f, "dekCheck"))
    }

    func testChecksAreNewestFirstDedupedAndCapped() {
        var c: [String] = []
        for x in ["a", "b", "c", "d", "e"] { c = HomeDeviceKey.withCheck(c, x) }
        XCTAssertEqual(c, ["e", "d", "c", "b"])
        XCTAssertEqual(HomeDeviceKey.withCheck(c, "c"), ["c", "e", "d", "b"])
    }

    func testLabelNamesTheAppLikeABrowser() {
        XCTAssertEqual(HomeDeviceKey.label(deviceNoun: "iPhone"), "Eleven on iPhone")
        XCTAssertEqual(HomeDeviceKey.label(deviceNoun: "Mac"), "Eleven on Mac")
    }

    // ---- unlock + the substitution defence ----------------------------------------

    func testUnlockOpensATrustedDEKOnly() throws {
        let f = try fixture()
        let keys = try XCTUnwrap(f["keys"] as? [String: String])
        let real = try dek(f)
        let trusted = try vectorDevice(f, checks: [HomeDeviceKey.dekCheck(real)])
        XCTAssertEqual(trusted.unlock(keys: keys)?.withUnsafeBytes { Data($0) }, real.withUnsafeBytes { Data($0) })
        // A device that never saw this DEK arrive legitimately refuses it —
        // a server that wrapped a DEK of its choosing to the pub gets nothing.
        XCTAssertNil(try vectorDevice(f, checks: []).unlock(keys: keys))
        XCTAssertNil(try vectorDevice(f, checks: ["someOtherCheck"]).unlock(keys: keys))
    }

    func testAServerChosenDEKWrappedToThisDeviceIsRefused() throws {
        let f = try fixture()
        let real = try dek(f)
        let device = try vectorDevice(f, checks: [HomeDeviceKey.dekCheck(real)])
        let planted = SymmetricKey(size: .bits256)
        let wrap = try ECIES.wrap(rawKey: planted.withUnsafeBytes { Data($0) }, recipientPubB64: device.pub)
        XCTAssertNil(device.unlock(keys: [device.entryName: wrap]))
        // …and so the envelope-level unlock refuses a vault sealed under it.
        let envelope = try HomeVault.sealRawObject(["v": 1, "servers": [[String: Any]]()],
                                                   keys: [device.entryName: wrap], dek: planted)
        XCTAssertNil(HomeSync.unlockWithDevice(envelope, device: device))
    }

    func testUnlockWithDeviceOpensTheVectorEnvelope() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        let device = try vectorDevice(f, checks: [HomeDeviceKey.dekCheck(try dek(f))])
        let opened = try XCTUnwrap(HomeSync.unlockWithDevice(envelope, device: device))
        XCTAssertEqual(opened.contents.servers.first?.url, "https://test.example.com")
    }

    // ---- adding this device's wrap ----------------------------------------------------

    func testAddingThisDeviceKeepsEveryOtherEntryAndField() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        let key = try dek(f)
        let me = newDevice()
        guard case .sealed(let out) = try HomeSync.addingDeviceWrap(envelope, dek: key, device: me, now: 1234)
        else { return XCTFail("expected a re-sealed envelope") }

        let keys = try HomeCrypto.unpack(out).keys
        let before = try XCTUnwrap(f["keys"] as? [String: String])
        for (name, wrap) in before { XCTAssertEqual(keys[name], wrap, "\(name) must ride through") }
        XCTAssertEqual(keys.count, before.count + 1)
        // Our wrap is the web's format: the shared ECIES opens it to the DEK.
        let raw = try ECIES.unwrap(wrappedB64: try XCTUnwrap(keys[me.entryName]), privPkcs8B64: me.privB64)
        XCTAssertEqual(raw, key.withUnsafeBytes { Data($0) })

        let obj = try HomeVault.openRawObject(out, dek: key)
        let devices = try XCTUnwrap(obj["devices"] as? [String: Any])
        XCTAssertNotNil(devices[try str(f, "deviceId")], "the browser's label survives")
        let mine = try XCTUnwrap(devices[me.id] as? [String: Any])
        XCTAssertEqual(mine["label"] as? String, "Eleven on iPhone")
        XCTAssertEqual(mine["pub"] as? String, me.pub)
        XCTAssertEqual((mine["added"] as? NSNumber)?.doubleValue, 1234)
        XCTAssertNotNil(obj["futureField"])
        XCTAssertEqual((obj["servers"] as? [[String: Any]])?.count, 1)

        // Idempotent: a second pass has nothing to do.
        XCTAssertEqual(try HomeSync.addingDeviceWrap(out, dek: key, device: me, now: 99), .unchanged)
    }

    func testAWrapWithoutALabelJustGainsTheLabel() throws {
        let f = try fixture()
        let key = try dek(f)
        let me = newDevice()
        let wrap = try me.wrap(key)
        let envelope = try HomeVault.sealRawObject(["v": 1, "servers": [[String: Any]]()],
                                                   keys: [me.entryName: wrap, "cred-abc": "x"], dek: key)
        guard case .sealed(let out) = try HomeSync.addingDeviceWrap(envelope, dek: key, device: me, now: 1)
        else { return XCTFail("expected the label to be added") }
        XCTAssertEqual(try HomeCrypto.unpack(out).keys[me.entryName], wrap, "the existing wrap is kept")
        XCTAssertNotNil((try HomeVault.openRawObject(out, dek: key)["devices"] as? [String: Any])?[me.id])
    }

    func testTheCapRefusesRatherThanEvicts() throws {
        let key = SymmetricKey(size: .bits256)
        var keys: [String: String] = [:]
        for _ in 0..<HomeDeviceKey.maxWraps { keys[newDevice().entryName] = "w" }
        let envelope = try HomeVault.sealRawObject(["v": 1, "servers": [[String: Any]]()], keys: keys, dek: key)
        XCTAssertEqual(try HomeSync.addingDeviceWrap(envelope, dek: key, device: newDevice(), now: 1), .atCap)
    }

    func testTheWrongDEKThrowsInsteadOfWrapping() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        XCTAssertThrowsError(try HomeSync.addingDeviceWrap(envelope, dek: SymmetricKey(size: .bits256),
                                                          device: newDevice(), now: 1))
    }

    // ---- a fresh account's first vault --------------------------------------------------

    func testFirstVaultHasThisDeviceAsItsOneWayIn() throws {
        let key = SymmetricKey(size: .bits256)
        let me = newDevice()
        let inst = SavedInstance(origin: "https://a.example", deviceToken: "t", screenName: "Ada",
                                 userPub: "p", userPriv: "k", groupName: "A", starred: true)
        let out = try HomeSync.firstVault(instances: [inst], dek: key, device: me, now: 5)
        let keys = try HomeCrypto.unpack(out).keys
        XCTAssertEqual(Array(keys.keys), [me.entryName], "never a keyless vault, and nothing else wrapped")
        let contents = try HomeVault.open(out, dek: key)
        XCTAssertEqual(contents.servers.map(\.url), ["https://a.example"])
        XCTAssertEqual(contents.servers.first?.credentials?.userPriv, "k")
        XCTAssertEqual(contents.servers.first?.isStarred, true)
        let devices = try XCTUnwrap(try HomeVault.openRawObject(out, dek: key)["devices"] as? [String: Any])
        XCTAssertEqual((devices[me.id] as? [String: Any])?["label"] as? String, "Eleven on iPhone")
        // And this device's own (trusting) key opens it, end to end.
        var trusting = me
        trusting.checks = [HomeDeviceKey.dekCheck(key)]
        XCTAssertNotNil(HomeSync.unlockWithDevice(out, device: trusting))
    }

    // ---- the header edits -----------------------------------------------------------------

    func testRekeyKeepsTheBodyAndRefusesAKeylessEnvelope() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        var keys = try HomeCrypto.unpack(envelope).keys
        keys.removeValue(forKey: "device/" + (try str(f, "deviceId")))
        let out = try HomeCrypto.rekey(envelope, keys: keys)
        XCTAssertEqual(try HomeCrypto.unpack(out).keys, keys)
        XCTAssertEqual(try HomeCrypto.unpack(out).body, try HomeCrypto.unpack(envelope).body)
        XCTAssertNoThrow(try HomeVault.openRawObject(out, dek: try dek(f)))
        XCTAssertThrowsError(try HomeCrypto.rekey(envelope, keys: [:]))
        XCTAssertThrowsError(try HomeVault.sealRawObject(["v": 1], keys: [:], dek: try dek(f)))
    }

    // The rule of hasWayInBeyondDevices in home/test/devicekey.test.mjs.
    func testSignOutWarnsUnlessSomethingBeyondDevicesOpensTheSpaces() {
        let me = newDevice(), other = newDevice()
        func risk(_ keys: [String: String], live: Set<String>? = nil) -> HomeSync.SignOutRisk {
            HomeSync.signOutRisk(keys: keys, deviceID: me.id, livePasskeys: live)
        }
        let alone = [me.entryName: "w"]
        let both = [me.entryName: "w", other.entryName: "w"]
        XCTAssertEqual(risk(alone), .onlyThisDevice)
        XCTAssertEqual(risk(both), .onlyDevices, "the other device's key may already be gone")
        XCTAssertEqual(risk(both.merging([Phrase.entry: "p"]) { a, _ in a }), .none)
        XCTAssertEqual(risk(both.merging(["newer/kind": "w"]) { a, _ in a }), .none)
        let passkey = alone.merging(["cred": "x"]) { a, _ in a }
        XCTAssertEqual(risk(passkey), .none, "listing not loaded: count it")
        XCTAssertEqual(risk(passkey, live: ["cred"]), .none)
        XCTAssertEqual(risk(passkey, live: []), .onlyThisDevice, "that passkey was removed")
        XCTAssertEqual(risk(["cred": "x"]), .none, "this device opens nothing")
    }

    // ---- the session's fresh flag --------------------------------------------------------

    func testFreshFlagRoundTripsAndOldSessionsDecodeWithoutIt() throws {
        var s = HomeSession(token: "t", credentialID: "", dek: SymmetricKey(size: .bits256))
        s.fresh = true
        let back = try JSONDecoder().decode(HomeSession.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.fresh, true)
        let old = Data(#"{"token":"t","credentialID":"c","dekB64":""}"#.utf8)
        let legacy = try JSONDecoder().decode(HomeSession.self, from: old)
        XCTAssertNil(legacy.fresh)
        XCTAssertNil(legacy.dek)
    }
}
