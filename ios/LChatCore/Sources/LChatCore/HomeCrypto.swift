import CryptoKit
import Foundation

// 🤖 The home-server backup crypto, byte-compatible with home/web/static/crypto.js
// so a blob written by the web (or another device) opens here and vice-versa.
// The passkey's PRF output derives a per-credential KEK (HKDF); a random DEK
// encrypts the padded blob (AES-GCM); the DEK is wrapped to each enrolled
// passkey's KEK. The server only ever stores the opaque envelope.
//
// Wire formats mirrored EXACTLY (see crypto.js): encryptBytes = iv(12)||ct||tag,
// KEK = HKDF-SHA256(prf, salt:∅, info:"eleven-home-kek"), DEK wrap =
// b64url(encryptBytes(kek, rawDEK)), plaintext padded to 16 KiB with a 4-byte
// big-endian length prefix, envelope = "EHB1"||u32 headerLen||headerJSON||body.
public enum HomeCrypto {
    public static let blobPad = 16384

    // The fixed, public PRF eval input — secrecy lives in the passkey, not here.
    public static var prfEvalInput: Data { Data("eleven-home-kek-v1".utf8) }

    // ---- primitives (iv(12)||ct||tag, matching WebCrypto AES-GCM) -----------

    static func encryptBytes(key: SymmetricKey, _ plain: Data) throws -> Data {
        let iv = AES.GCM.Nonce() // 12 random bytes
        let sealed = try AES.GCM.seal(plain, using: key, nonce: iv)
        // WebCrypto appends the 16-byte tag to the ciphertext; CryptoKit keeps
        // them apart. Concatenate to match: iv || ciphertext || tag.
        return Data(iv) + sealed.ciphertext + sealed.tag
    }

    static func decryptBytes(key: SymmetricKey, _ combined: Data) throws -> Data {
        let iv = combined.prefix(12)
        let rest = combined.dropFirst(12)
        let ct = rest.dropLast(16)
        let tag = rest.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv),
                                        ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: key)
    }

    // ---- PRF → KEK ----------------------------------------------------------

    public static func kekFromPRF(_ prfOutput: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: prfOutput),
            salt: Data(),
            info: Data("eleven-home-kek".utf8),
            outputByteCount: 32)
    }

    // ---- DEK wrap / unwrap --------------------------------------------------

    public static func wrapDEK(_ dek: SymmetricKey, kek: SymmetricKey) throws -> String {
        let raw = dek.withUnsafeBytes { Data($0) }
        return try encryptBytes(key: kek, raw).base64urlEncodedString()
    }

    public static func unwrapDEK(_ wrappedB64: String, kek: SymmetricKey) throws -> SymmetricKey {
        guard let wrapped = Data(base64urlEncoded: wrappedB64) else { throw HomeCryptoError.badBlob }
        return SymmetricKey(data: try decryptBytes(key: kek, wrapped))
    }

    // ---- fixed-size padding (length leaks nothing) --------------------------

    static func pad(_ bytes: Data) throws -> Data {
        guard bytes.count <= blobPad - 4 else { throw HomeCryptoError.tooLarge }
        var out = Data(count: blobPad)
        let len = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: len) { out.replaceSubrange(0..<4, with: $0) }
        out.replaceSubrange(4..<(4 + bytes.count), with: bytes)
        return out
    }

    static func unpad(_ bytes: Data) throws -> Data {
        guard bytes.count >= 4 else { throw HomeCryptoError.badBlob }
        let len = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let start = 4, end = 4 + Int(len)
        guard end <= bytes.count else { throw HomeCryptoError.badBlob }
        return bytes.subdata(in: start..<end)
    }

    // ---- the envelope: "EHB1" || u32 headerLen || header || iv||ct||tag ------

    private static let magic = Data("EHB1".utf8)

    /// Split an envelope into (wrapped-key header, encrypted body) without
    /// decrypting — to find our wrapped DEK and to re-seal preserving others'.
    public static func unpack(_ bytes: Data) throws -> (keys: [String: String], body: Data) {
        guard bytes.count >= 8, bytes.prefix(4) == magic else { throw HomeCryptoError.badBlob }
        let headerLen = bytes.subdata(in: 4..<8).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let headerEnd = 8 + Int(headerLen)
        guard headerEnd <= bytes.count else { throw HomeCryptoError.badBlob }
        let headerData = bytes.subdata(in: 8..<headerEnd)
        struct Header: Decodable { let keys: [String: String]? }
        let header = try JSONDecoder().decode(Header.self, from: headerData)
        return (header.keys ?? [:], bytes.subdata(in: headerEnd..<bytes.count))
    }

    /// Decrypt an envelope's body with an already-unwrapped DEK → the JSON obj.
    public static func openBlob(_ bytes: Data, dek: SymmetricKey) throws -> (obj: Data, keys: [String: String]) {
        let (keys, body) = try unpack(bytes)
        let obj = try unpad(decryptBytes(key: dek, body))
        return (obj, keys)
    }

    /// Seal a JSON obj (raw bytes) under the DEK, packed with the wrapped-key
    /// header. `keys` is [credentialId: wrappedDEK].
    public static func sealBlob(objJSON: Data, dek: SymmetricKey, keys: [String: String]) throws -> Data {
        try pack(keys: keys, body: encryptBytes(key: dek, pad(objJSON)))
    }

    /// 🤖 Re-header an envelope: the same encrypted body under a new keys map
    /// — the web's rekeyEnvelope. Needs no DEK, so a sign-out can retire this
    /// device's wrap without opening anything.
    public static func rekey(_ bytes: Data, keys: [String: String]) throws -> Data {
        try pack(keys: keys, body: unpack(bytes).body)
    }

    static func pack(keys: [String: String], body: Data) throws -> Data {
        // Never a keyless envelope: nothing could ever open it again.
        guard !keys.isEmpty else { throw HomeCryptoError.noKeys }
        let header = try JSONSerialization.data(withJSONObject: ["keys": keys],
                                                options: [.sortedKeys])
        var out = magic
        var headerLen = UInt32(header.count).bigEndian
        out.append(Data(bytes: &headerLen, count: 4))
        out.append(header)
        out.append(body)
        return out
    }

    public static func generateDEK() -> SymmetricKey { SymmetricKey(size: .bits256) }
}

public enum HomeCryptoError: Error { case badBlob, tooLarge, noKeys }
