import Foundation
import CryptoKit

// 🤖 The invite-link key derivation, byte-compatible with web/static/crypto.js
// (deriveInvite / randomSecret) and invite.js (buildInviteFragment): the
// secret T rides ONLY in the link's #fragment; the server stores the derived
// lookup id + claim hash + wrapped blobs it can't open. See
// docs/invite-redesign.md.
public enum InviteCrypto {
    public struct Derived {
        public let id: String          // b64url HKDF("lchat-invite-id")
        public let wrapKey: GroupKey   // AES-GCM from HKDF("lchat-invite-wrap")
        public let claimSecret: String // b64url HKDF("lchat-invite-claim") — sent raw to CLAIM
        public let claimHash: String   // lowercase hex SHA-256 of the claim secret (stored on MINT)
    }

    /// A fresh 128-bit invite secret (crypto.js randomSecret).
    public static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64urlEncodedString()
    }

    public static func derive(_ tB64: String) throws -> Derived {
        guard let t = Data(base64urlEncoded: tB64) else { throw CryptoError.badBlob }
        let ikm = SymmetricKey(data: t)
        func bits(_ info: String) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data(),
                                   info: Data(info.utf8), outputByteCount: 32)
                .withUnsafeBytes { Data($0) }
        }
        let claimSecret = bits("lchat-invite-claim").base64urlEncodedString()
        let claimHash = SHA256.hash(data: Data(claimSecret.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Derived(id: bits("lchat-invite-id").base64urlEncodedString(),
                       wrapKey: try GroupKey(rawKey: bits("lchat-invite-wrap")),
                       claimSecret: claimSecret,
                       claimHash: claimHash)
    }

    /// invite.js buildInviteFragment: "e1.<T>" or "e1.<T>~<encoded name>".
    /// "~" is escaped in the name (unlike encodeURIComponent) so it can never
    /// collide with the slot separator — the web builder does the same.
    public static func fragment(_ tB64: String, name: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!*'()") // encodeURIComponent's survivors, minus "~"
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "e1." + tB64 + (encoded.isEmpty ? "" : "~" + encoded)
    }
}
