import XCTest
@testable import LChatCore

// The sealed-branding KDF must agree byte-for-byte with the web
// (crypto.js deriveBrandingKey) — the pinned vector here is the SAME one
// test/crypto.test.mjs pins. If this fails you changed the derivation;
// don't re-pin — sealed blobs already at rest would silently brick.
final class SealedBrandingTests: XCTestCase {
    private let vectorB = "k3m7p2qx4f"
    private let vectorSalt = "AAECAwQFBgcICQoLDA0ODw" // bytes 0x00..0x0f
    private let vectorBlob =
        "uu9h74mrboFkgWSzYhnd67QKxlD7k9t6nJ79flw9UKkdkTMIZRTtxOcBW-ivDIckbudRf9uB64AXiGB4qcPfOA"

    func testPinnedWebVectorDecrypts() throws {
        struct Pin: Codable { let name: String; let emoji: String }
        let key = try SealedBrandingCrypto.deriveKey(b: vectorB, saltB64url: vectorSalt)
        let pin = try key.decryptJSON(Pin.self, blob: vectorBlob)
        XCTAssertEqual(pin.name, "Vector Pin")
        XCTAssertEqual(pin.emoji, "🔏")
    }

    func testWrongKeyOrSaltFailsClosed() throws {
        let wrongB = try SealedBrandingCrypto.deriveKey(b: "aaaaaaaaaa", saltB64url: vectorSalt)
        XCTAssertThrowsError(try wrongB.decryptJSON(SealedBranding.self, blob: vectorBlob))
        let wrongSalt = try SealedBrandingCrypto.deriveKey(b: vectorB, saltB64url: "_w0ODQwLCgkIBwYFBAMCAQA")
        XCTAssertThrowsError(try wrongSalt.decryptJSON(SealedBranding.self, blob: vectorBlob))
    }

    func testEmptyInputsThrow() {
        XCTAssertThrowsError(try SealedBrandingCrypto.deriveKey(b: "", saltB64url: vectorSalt))
        XCTAssertThrowsError(try SealedBrandingCrypto.deriveKey(b: vectorB, saltB64url: ""))
    }

    // The sealed avatar path: bytes encrypted under the derived key round-trip
    // through the same iv||ct format the web's encryptBytes produces.
    func testAvatarBytesRoundTrip() throws {
        let key = try SealedBrandingCrypto.deriveKey(b: vectorB, saltB64url: vectorSalt)
        let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5])
        let sealed = try key.encryptBytes(photo)
        XCTAssertEqual(try key.decryptBytes(sealed), photo)
    }

    // The blob's field names are the contract with the web (sealBrandingNow's
    // JSON) — decode a literal to keep them pinned.
    func testBrandingBlobFieldNames() throws {
        let json = """
        {"name":"Family","description":"Us","admin_name":"Paul",
         "admin_email":"p@x.com","avatar_alt":"A sunflower","avatar_mime":"image/jpeg"}
        """.data(using: .utf8)!
        let b = try JSONDecoder().decode(SealedBranding.self, from: json)
        XCTAssertEqual(b.name, "Family")
        XCTAssertEqual(b.avatar_mime, "image/jpeg")
    }
}
