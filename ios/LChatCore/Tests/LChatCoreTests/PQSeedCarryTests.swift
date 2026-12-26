import XCTest
@testable import LChatCore

// 🤖 The post-quantum seed survives every native hand-off it rides
// (docs/pq-key-wrap.md § Rollout step 3): the Keychain list, the vault's
// typed credentials, a re-save from an older copy, and the raw vault patch.
final class PQSeedCarryTests: XCTestCase {
    private func inst(token: String = "t", pub: String = "P", priv: String = "K",
                      seed: String? = nil) -> SavedInstance {
        SavedInstance(origin: "https://a.example", deviceToken: token, screenName: "Me",
                      userPub: pub, userPriv: priv, userPqPriv: seed)
    }

    func testSavedListsFromBeforeTheSeedStillDecode() throws {
        let old = #"[{"origin":"https://a.example","deviceToken":"t","screenName":"Me","userPub":"P","userPriv":"K","myUserId":"u","groupName":"G"}]"#
        let list = try JSONDecoder().decode([SavedInstance].self, from: Data(old.utf8))
        XCTAssertNil(list[0].userPqPriv)
        let round = try JSONDecoder().decode(SavedInstance.self,
                                             from: JSONEncoder().encode(inst(seed: "SEED")))
        XCTAssertEqual(round.userPqPriv, "SEED")
    }

    func testVaultCredentialsCarryTheSeed() throws {
        let old = #"{"token":"t","userPub":"P","userPriv":"K"}"#
        XCTAssertNil(try JSONDecoder().decode(HomeVault.Server.Credentials.self,
                                              from: Data(old.utf8)).userPqPriv)
        let creds = HomeVault.Server.Credentials(token: "t", userPub: "P", userPriv: "K",
                                                 name: "Me", userPqPriv: "SEED")
        let json = String(decoding: try JSONEncoder().encode(creds), as: UTF8.self)
        XCTAssertTrue(json.contains("\"userPqPriv\":\"SEED\""))
        // Without a seed the field is omitted, so a pushed entry looks as before.
        let bare = String(decoding: try JSONEncoder().encode(
            HomeVault.Server.Credentials(token: "t", userPub: "P", userPriv: "K")), as: UTF8.self)
        XCTAssertFalse(bare.contains("userPqPriv"))
    }

    func testKeepingSeed() {
        // An older copy of the same keypair keeps ours, even with another
        // device's token (each device has its own).
        XCTAssertEqual(inst(token: "other-device").keepingSeed(from: inst(seed: "SEED")).userPqPriv, "SEED")
        // A seed already present wins.
        XCTAssertEqual(inst(seed: "MINE").keepingSeed(from: inst(seed: "SEED")).userPqPriv, "MINE")
        // A different keypair never inherits one.
        XCTAssertNil(inst(pub: "P2", priv: "K2").keepingSeed(from: inst(seed: "SEED")).userPqPriv)
        XCTAssertNil(inst().keepingSeed(from: nil).userPqPriv)
    }

    func testPatchedVaultKeepsWritesOrDropsTheSeed() {
        func vault(_ creds: [String: Any]) -> [String: Any] {
            ["v": 1, "servers": [["url": "https://a.example", "credentials": creds]]]
        }
        func seed(_ obj: [String: Any]) -> String? {
            let s = (obj["servers"] as? [[String: Any]])?.first
            return (s?["credentials"] as? [String: Any])?["userPqPriv"] as? String
        }
        let saved: [String: Any] = ["token": "t", "userPub": "P", "userPriv": "K", "userPqPriv": "SEED"]
        // A device without the seed, same keypair: the vault's seed stays.
        XCTAssertEqual(seed(HomeSync.patchedVault(vault(saved), instances: [inst(token: "other")])), "SEED")
        // A device with a seed writes it.
        XCTAssertEqual(seed(HomeSync.patchedVault(vault(saved), instances: [inst(seed: "NEW")])), "NEW")
        // A different keypair: the stale seed is dropped, never paired with it.
        var keys = SpaceKeys()
        keys.saw("P", at: "https://a.example")
        keys.joined(inst(pub: "P2", priv: "K2"), over: nil) // joined again here, so it goes over the saved one
        XCTAssertNil(seed(HomeSync.patchedVault(vault(saved), instances: [inst(pub: "P2", priv: "K2")], keys: keys)))
    }
}
