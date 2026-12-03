import CryptoKit
import Foundation

// 🤖 The hybrid (post-quantum) key wrap — the native twin of web/static/
// crypto.js's "post-quantum hybrid wrap" section and internal/e2ee/hybrid.go,
// byte for byte (docs/pq-key-wrap.md):
//
//   blob = 0x02 || ephPub(65) || kemCt(1568) || iv(12) || ciphertext || tag(16)
//   key  = HKDF-SHA256(ikm  = kemSecret || ecdhSecret || ephPub || recipientEcPub,
//                      salt = "", info = "lchat-hybrid-wrap-v2")
//   AAD  = the 1634-byte header (version, ephPub, kemCt)
//
// Opening needs both the member's P-256 private key and their ML-KEM-1024 key,
// so a break of elliptic curves alone doesn't open stored wraps. The ML-KEM
// private key is the 64-byte FIPS 203 seed — the form CryptoKit, Go's
// crypto/mlkem and noble (web) share, so the same base64url string moves
// between platforms. Pinned by internal/e2ee/testdata/pq-vectors.json
// (PQWrapVectorTests).
//
// ECIES's openers dispatch here on the leading byte: a classic blob always
// starts 0x04 (an uncompressed P-256 point), a hybrid one 0x02.
public enum PQWrap {
    static let version: UInt8 = 0x02
    private static let info = Data("lchat-hybrid-wrap-v2".utf8)
    private static let kemCtLen = 1568
    static let headerLen = 1 + 65 + kemCtLen

    public enum Failure: Error {
        /// A hybrid blob reached a device that has no ML-KEM key yet.
        case noPQKey
    }

    /// A fresh ML-KEM-1024 keypair as base64url: (1568-byte public key,
    /// 64-byte seed) — crypto.js generatePqKeypair's shape.
    public static func generateKeypair() throws -> (pub: String, seed: String) {
        let priv = try MLKEM1024.PrivateKey()
        return (priv.publicKey.rawRepresentation.base64urlEncodedString(),
                priv.seedRepresentation.base64urlEncodedString())
    }

    /// Re-derives the public key from a seed (crypto.js pqPublicFromPrivate).
    public static func publicKey(fromSeedB64 seedB64: String) throws -> String {
        try privateKey(seedB64).publicKey.rawRepresentation.base64urlEncodedString()
    }

    private static func privateKey(_ seedB64: String) throws -> MLKEM1024.PrivateKey {
        guard let seed = Data(base64urlEncoded: seedB64) else { throw CryptoError.badKey }
        return try MLKEM1024.PrivateKey(seedRepresentation: seed, publicKey: nil)
    }

    private static func key(kemSecret: SymmetricKey, ecdhSecret: SharedSecret,
                            ephPub: Data, recipientPub: Data) -> SymmetricKey {
        var ikm = kemSecret.withUnsafeBytes { Data($0) }
        ikm.append(ecdhSecret.withUnsafeBytes { Data($0) })
        ikm.append(ephPub)
        ikm.append(recipientPub)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm),
                                      salt: Data(), info: info, outputByteCount: 32)
    }

    /// Seals bytes to a recipient's P-256 + ML-KEM public keys (base64url) —
    /// crypto.js sealHybrid. `wrap` and `seal` below are the typed entry points.
    static func sealBytes(_ plaintext: Data, recipientPubB64: String, recipientPQPubB64: String) throws -> String {
        guard let recipientRaw = Data(base64urlEncoded: recipientPubB64),
              let pqRaw = Data(base64urlEncoded: recipientPQPubB64) else { throw CryptoError.badWrap }
        do {
            let recipient = try P256.KeyAgreement.PublicKey(x963Representation: recipientRaw)
            let pqPub = try MLKEM1024.PublicKey(rawRepresentation: pqRaw)
            let eph = P256.KeyAgreement.PrivateKey()
            let ecdh = try eph.sharedSecretFromKeyAgreement(with: recipient)
            let kem = try pqPub.encapsulate()
            let ephPub = eph.publicKey.x963Representation
            var header = Data([version])
            header.append(ephPub)
            header.append(kem.encapsulated)
            let aes = key(kemSecret: kem.sharedSecret, ecdhSecret: ecdh,
                          ephPub: ephPub, recipientPub: recipient.x963Representation)
            let box = try AES.GCM.seal(plaintext, using: aes, authenticating: header)
            guard let combined = box.combined else { throw CryptoError.sealFailed } // iv||ct||tag
            return (header + combined).base64urlEncodedString()
        } catch {
            throw CryptoError.badWrap
        }
    }

    /// crypto.js wrapThreadKeyHybrid: a 32-byte thread/instance key.
    public static func wrap(rawKey: Data, recipientPubB64: String, recipientPQPubB64: String) throws -> String {
        guard rawKey.count == 32 else { throw CryptoError.badWrap }
        return try sealBytes(rawKey, recipientPubB64: recipientPubB64, recipientPQPubB64: recipientPQPubB64)
    }

    /// crypto.js sealForPubHybrid's byte layer (the JSON is the caller's).
    public static func seal(bytes: Data, recipientPubB64: String, recipientPQPubB64: String) throws -> String {
        try sealBytes(bytes, recipientPubB64: recipientPubB64, recipientPQPubB64: recipientPQPubB64)
    }

    /// Opens a hybrid blob (already base64url-decoded, leading 0x02). Throws
    /// `Failure.noPQKey` when there's no ML-KEM key, so callers can tell "this
    /// device hasn't been given its post-quantum key" from a corrupt blob.
    static func open(blob: Data, priv: P256.KeyAgreement.PrivateKey, pqSeedB64: String?) throws -> Data {
        guard let pqSeedB64, !pqSeedB64.isEmpty else { throw Failure.noPQKey }
        guard blob.count >= headerLen + 12 + 16 else { throw CryptoError.badWrap }
        let start = blob.startIndex
        let header = blob[start ..< start + headerLen]
        let ephPub = blob[start + 1 ..< start + 66]
        let kemCt = blob[start + 66 ..< start + headerLen]
        do {
            let eph = try P256.KeyAgreement.PublicKey(x963Representation: ephPub)
            let ecdh = try priv.sharedSecretFromKeyAgreement(with: eph)
            let kemSecret = try privateKey(pqSeedB64).decapsulate(kemCt)
            let aes = key(kemSecret: kemSecret, ecdhSecret: ecdh,
                          ephPub: Data(ephPub), recipientPub: priv.publicKey.x963Representation)
            let box = try AES.GCM.SealedBox(combined: blob[(start + headerLen)...])
            return try AES.GCM.open(box, using: aes, authenticating: header)
        } catch {
            throw CryptoError.badWrap
        }
    }
}
