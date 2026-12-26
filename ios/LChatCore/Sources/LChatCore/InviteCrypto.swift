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
        public let bindKey: String     // b64url HKDF("lchat-invite-bind") — key transparency (#573)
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
                       claimHash: claimHash,
                       bindKey: bits("lchat-invite-bind").base64urlEncodedString())
    }

    // Key transparency (#573, docs/tamper-evidence.md): the joiner MACs its
    // published public key under bindKey (derived from T) so a T-holder (the
    // inviter) can verify the roster key wasn't substituted. Byte-compatible
    // with crypto.js bindMac/verifyBindMac — HMAC-SHA256 over the DECODED
    // public-key bytes (not the base64url string), so a server re-encoding the
    // roster string can't break an honest member's verify.

    /// Sign a public key: bindMac(bindKey, pub) = HMAC-SHA256(decode(pub)) keyed
    /// by decode(bindKey). Inputs and output are base64url. Returns nil on
    /// malformed input.
    public static func bindMac(bindKeyB64: String, pubB64: String) -> String? {
        guard let keyData = Data(base64urlEncoded: bindKeyB64),
              let pubData = Data(base64urlEncoded: pubB64) else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: pubData, using: SymmetricKey(data: keyData))
        return Data(mac).base64urlEncodedString()
    }

    /// The same for an invite that was sent again: its keys, with a comma
    /// between them. Every link sent still works, so any of them will do.
    static func verifyBindMac(anyOf bindKeysB64: String, pubB64: String, macB64: String) -> Bool {
        bindKeysB64.split(separator: ",").contains { verifyBindMac(bindKeyB64: String($0), pubB64: pubB64, macB64: macB64) }
    }

    /// A person's keys with this link's added: the last ten, as on the web
    /// (invitebinds.js).
    static func bindKeys(_ kept: String?, adding key: String) -> String {
        ((kept ?? "").split(separator: ",").map(String.init).filter { $0 != key } + [key]).suffix(10).joined(separator: ",")
    }

    /// Verify a bind-MAC — false (never throws) on any malformed input.
    public static func verifyBindMac(bindKeyB64: String, pubB64: String, macB64: String) -> Bool {
        guard !bindKeyB64.isEmpty, !pubB64.isEmpty, !macB64.isEmpty,
              let keyData = Data(base64urlEncoded: bindKeyB64),
              let pubData = Data(base64urlEncoded: pubB64),
              let macData = Data(base64urlEncoded: macB64) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(macData, authenticating: pubData, using: SymmetricKey(data: keyData))
    }

    /// invite.js buildInviteFragment: "e1.<T>", "e1.<T>~<encoded name>", or
    /// "e1.<T>~<encoded name>~<branding key>" (name slot kept, possibly empty,
    /// whenever b is present). "~" is escaped in the name (unlike
    /// encodeURIComponent) so it can never collide with the slot separator —
    /// the web builder does the same.
    public static func fragment(_ tB64: String, name: String, b: String = "") -> String {
        // ASCII only, exactly encodeURIComponent's survivors minus "~":
        // CharacterSet.alphanumerics would pass "ë" through unescaped where
        // the web encodes it.
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-_.!*'()")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        var f = "e1." + tB64
        if !encoded.isEmpty || !b.isEmpty { f += "~" + encoded }
        if !b.isEmpty { f += "~" + b }
        return f
    }
}
