import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 The vault keys-map contract (home/web/static/devicekey.js), read from the
// SOURCE TREE — the same home/test/vault-keys.vectors.json the web suite
// (home/test/devicekey.test.mjs) runs, so there's no copied fixture to drift.
//
// What natives must hold: the home vault's cleartext keys map is shared by
// every way in — passkey wraps (a bare credential id), the web's per-browser
// device wraps ("device/<id>": the DEK ECIES-wrapped with the same
// lchat-thread-wrap format as a thread key), and whatever a future build
// adds. A native writer must round-trip every entry and every object field it
// doesn't own; dropping one would silently lock a browser (or a newer app) out
// of the saved list.
final class VaultKeysVectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "home/test/vault-keys.vectors.json")
    }

    private func fixture() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.url)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["fixture"] as? [String: Any], "vector file has no fixture")
    }

    private func str(_ f: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(f[key] as? String, "fixture.\(key) missing")
    }

    private func dek(_ f: [String: Any]) throws -> SymmetricKey {
        SymmetricKey(data: try XCTUnwrap(Data(base64urlEncoded: try str(f, "dekRaw"))))
    }

    /// The device wrap is the thread-key ECIES format: Swift's existing unwrap
    /// recovers the DEK with the device's private key.
    func testDeviceWrapUnwrapsWithTheSharedECIES() throws {
        let f = try fixture()
        let raw = try ECIES.unwrap(wrappedB64: try str(f, "deviceWrap"),
                                    privPkcs8B64: try str(f, "devicePrivPkcs8"))
        XCTAssertEqual(raw, Data(base64urlEncoded: try str(f, "dekRaw")))
    }

    /// The header parses with every entry intact — passkey, device, future.
    func testEnvelopeHeaderKeepsEveryEntry() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        let want = try XCTUnwrap(f["keys"] as? [String: String])
        let (keys, _) = try HomeCrypto.unpack(envelope)
        XCTAssertEqual(keys, want)
        XCTAssertNotNil(keys["device/" + (try str(f, "deviceId"))])
    }

    /// HomeSync's write path (openRawObject → sealRawObject) round-trips the
    /// keys map exactly and every object field, known or not.
    func testRawReadModifyWriteRoundTripsUnknownEntriesAndFields() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        let key = try dek(f)
        var obj = try HomeVault.openRawObject(envelope, dek: key)
        XCTAssertNotNil(obj["devices"], "the web's device labels ride inside the object")
        XCTAssertNotNil(obj["futureField"])
        obj["servers"] = [["url": "https://new.example.com", "name": "New"]] // a native edit
        let resealed = try HomeVault.sealRawObject(obj, existingEnvelope: envelope, dek: key)

        let (keys, _) = try HomeCrypto.unpack(resealed)
        XCTAssertEqual(keys, try XCTUnwrap(f["keys"] as? [String: String]),
                       "a native write must never drop a device wrap or a future entry")
        let back = try HomeVault.openRawObject(resealed, dek: key)
        let wantDevices = try XCTUnwrap((f["obj"] as? [String: Any])?["devices"] as? NSDictionary)
        XCTAssertEqual(back["devices"] as? NSDictionary, wantDevices)
        XCTAssertEqual((back["futureField"] as? [String: Any])?["kept"] as? Bool, true)
    }

    /// The typed seal keeps the header AND the object fields it doesn't model.
    func testTypedSealKeepsKeysAndUnknownFields() throws {
        let f = try fixture()
        let envelope = try XCTUnwrap(Data(base64urlEncoded: try str(f, "envelope")))
        let key = try dek(f)
        var contents = try HomeVault.open(envelope, dek: key)
        contents.servers.append(HomeVault.Server(url: "https://b.example.com", name: "B"))
        let resealed = try HomeVault.seal(contents, existingEnvelope: envelope, dek: key)
        let (keys, _) = try HomeCrypto.unpack(resealed)
        XCTAssertEqual(keys, try XCTUnwrap(f["keys"] as? [String: String]))
        let back = try HomeVault.openRawObject(resealed, dek: key)
        XCTAssertNotNil(back["devices"])
        XCTAssertNotNil(back["futureField"])
        XCTAssertEqual((back["servers"] as? [[String: Any]])?.count, 2)
    }
}
