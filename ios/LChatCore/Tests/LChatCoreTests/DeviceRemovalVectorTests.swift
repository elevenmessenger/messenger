import CryptoKit
import Foundation
import XCTest
@testable import LChatCore

// 🤖 Removing a device so it sticks — read from the SOURCE TREE, the same
// home/test/device-removal.vectors.json the web (deviceremoval.test.mjs) and
// the server (devicesessions_test.go) read. Natives must derive the same
// device-session revokeKey/tag (or a removal made on the web can't sign an
// app out), agree on when a tombstone is in force (or an app quietly adds
// itself back), and make the same removal / re-add edits.
final class DeviceRemovalVectorTests: XCTestCase {
    private static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                // Tests/LChatCoreTests
            .deletingLastPathComponent()                // Tests
            .deletingLastPathComponent()                // LChatCore
            .deletingLastPathComponent()                // ios
            .deletingLastPathComponent()                // repo
            .appending(path: "home/test/device-removal.vectors.json")
    }

    private func vector() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testSessionDerivationMatchesTheVector() throws {
        let s = try XCTUnwrap(try vector()["session"] as? [String: String])
        let dek = SymmetricKey(data: try XCTUnwrap(Data(base64urlEncoded: try XCTUnwrap(s["dekRaw"]))))
        let key = HomeDeviceRemoval.revokeKey(dek: dek, deviceID: try XCTUnwrap(s["deviceId"]))
        XCTAssertEqual(key, s["revokeKey"])
        XCTAssertEqual(HomeDeviceRemoval.sessionTag(revokeKeyB64: key), s["tag"])
        XCTAssertNotEqual(HomeDeviceRemoval.revokeKey(dek: dek, deviceID: "EBESExQVFhcYGRobHB0eHw"), key)
    }

    func testEveryTombstoneCase() throws {
        let v = try vector()
        XCTAssertEqual(v["maxTombstones"] as? Int, HomeDeviceRemoval.maxTombstones)
        for c in try XCTUnwrap(v["tombstoned"] as? [[String: Any]]) {
            let obj = try XCTUnwrap(c["obj"] as? [String: Any])
            let id = try XCTUnwrap(c["id"] as? String)
            XCTAssertEqual(HomeDeviceRemoval.isTombstoned(obj: obj, id: id), c["tombstoned"] as? Bool,
                           c["note"] as? String ?? "")
        }
    }

    func testRemovalAndExplicitReaddEdits() throws {
        let v = try vector()
        let r = try XCTUnwrap(v["remove"] as? [String: Any])
        let before = try XCTUnwrap(r["before"] as? [String: Any])
        let after = try XCTUnwrap(r["after"] as? [String: Any])
        let id = try XCTUnwrap(r["id"] as? String)
        let now = try XCTUnwrap((r["now"] as? NSNumber)?.doubleValue)
        let got = HomeDeviceRemoval.withRemovedDevice(
            obj: try XCTUnwrap(before["obj"] as? [String: Any]),
            keys: try XCTUnwrap(before["keys"] as? [String: String]), id: id, now: now)
        XCTAssertEqual(got.keys, after["keys"] as? [String: String])
        XCTAssertEqual(got.obj as NSDictionary, try XCTUnwrap(after["obj"] as? [String: Any]) as NSDictionary)
        XCTAssertTrue(HomeDeviceRemoval.isTombstoned(obj: got.obj, id: id))

        let a = try XCTUnwrap(v["readd"] as? [String: Any])
        let added = try XCTUnwrap((a["added"] as? NSNumber)?.doubleValue)
        let cleared = HomeDeviceRemoval.withoutTombstone(obj: got.obj, id: id)
        let back = HomeDeviceKey.withDeviceWrap(obj: cleared, keys: got.keys, id: id,
                                                label: "Chrome on Windows", pub: "BPUB2", added: added,
                                                wrap: try XCTUnwrap(a["wrap"] as? String))
        let want = try XCTUnwrap(a["after"] as? [String: Any])
        XCTAssertEqual(back.keys, want["keys"] as? [String: String])
        XCTAssertEqual(back.obj as NSDictionary, try XCTUnwrap(want["obj"] as? [String: Any]) as NSDictionary)
        XCTAssertFalse(HomeDeviceRemoval.isTombstoned(obj: back.obj, id: id))
    }

    /// The automatic re-add refuses a tombstoned device (it signs out
    /// instead); an explicit unlock clears the tombstone and re-adds with a
    /// fresh `added` that outlives it.
    func testDeviceWrapEditRespectsTheTombstone() throws {
        let f = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.vaultKeysURL))
            as? [String: Any])["fixture"] as! [String: Any]
        let dek = SymmetricKey(data: try XCTUnwrap(Data(base64urlEncoded: f["dekRaw"] as! String)))
        let device = HomeDeviceKey.fixture(id: f["deviceId"] as! String,
                                           privPkcs8B64: f["devicePrivPkcs8"] as! String,
                                           pub: f["devicePub"] as! String, label: "Eleven on iPhone",
                                           checks: [HomeDeviceKey.dekCheck(dek)])
        let obj = try XCTUnwrap(f["obj"] as? [String: Any])
        let keys = try XCTUnwrap(f["keys"] as? [String: String])
        let removed = HomeDeviceRemoval.withRemovedDevice(obj: obj, keys: keys, id: device.id, now: 1_790_000_300_000)
        let envelope = try HomeVault.sealRawObject(removed.obj, keys: removed.keys, dek: dek)

        XCTAssertEqual(try HomeSync.addingDeviceWrap(envelope, dek: dek, device: device, now: 1_790_000_400_000),
                       .removed)
        guard case .sealed(let back) = try HomeSync.addingDeviceWrap(envelope, dek: dek, device: device,
                                                                      now: 1_790_000_400_000, explicit: true)
        else { return XCTFail("an explicit unlock re-adds") }
        let reopened = try HomeVault.openRawObject(back, dek: dek)
        XCTAssertFalse(HomeDeviceRemoval.isTombstoned(obj: reopened, id: device.id))
        XCTAssertNotNil(try HomeCrypto.unpack(back).keys[device.entryName])
        XCTAssertNotNil(device.unlock(keys: try HomeCrypto.unpack(back).keys))
    }

    func testRowsListDeviceWrapsOldestFirst() {
        let a = "AAECAwQFBgcICQoLDA0ODw", b = "EBESExQVFhcYGRobHB0eHw"
        let rows = HomeDeviceRemoval.rows(
            obj: ["devices": [a: ["label": "Safari on Mac", "added": 20], b: ["label": "", "added": 10]]],
            keys: ["device/" + a: "W", "device/" + b: "W", "cred-x": "W"], currentID: a)
        XCTAssertEqual(rows.map(\.id), [b, a])
        XCTAssertEqual(rows.map(\.label), ["A browser", "Safari on Mac"])
        XCTAssertEqual(rows.map(\.current), [false, true])
    }

    func testOthersLinePluralises() {
        XCTAssertNil(HomeDevicesModel.othersLine(0))
        XCTAssertEqual(HomeDevicesModel.othersLine(1), "1 other way to unlock is set up, too.")
        XCTAssertEqual(HomeDevicesModel.othersLine(2), "2 other ways to unlock are set up, too.")
    }

    func testRemovalCopyNeverSaysPasskeyOrBackup() {
        for s in [HomeRemoval.notice(deviceNoun: "iPhone"), HomeRemoval.confirmMessage(),
                  HomeSync.RemoveError.lastWayIn.errorDescription ?? ""] {
            XCTAssertFalse(s.lowercased().contains("passkey"), s)
            XCTAssertFalse(s.lowercased().contains("backup"), s)
        }
    }

    private static var vaultKeysURL: URL {
        url.deletingLastPathComponent().appending(path: "vault-keys.vectors.json")
    }
}
