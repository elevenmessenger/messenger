import CryptoKit
import Foundation

// 🤖 Rastrillo crypto v2 sealing: the native twin of internal/e2ee/v2.go and
// the post-quantum format Eleven converges on (docs/pq-key-wrap.md). The spec
// is rastrillo's docs/superpowers/specs/2026-12-04-crypto-v2-design.md.
// Rastrillo has no Swift twin of its own, so this one is ours. It is pinned by
// the same vectors as Go (internal/e2ee/testdata/rastrillo-golden-v2.json,
// PQSealV2VectorTests).
//
//   sealed = 02 ‖ 01 ‖ enc(1665) ‖ AES-256-GCM ciphertext ‖ tag
//
// That is HPKE (RFC 9180) base mode with KEM MLKEM1024-P384 (0x0051), KDF
// HKDF-SHA256 (0x0001) and AEAD AES-256-GCM (0x0002). CryptoKit's HPKE has
// no MLKEM1024-P384 suite, so this file builds it from CryptoKit's ML-KEM-1024,
// P-384, SHA3-256 and HMAC, plus SHAKE256.swift:
//
//   - A box key is a 32-byte seed. SHAKE256(seed) gives the 64-byte ML-KEM
//     seed, then 48-byte P-384 scalar candidates until one is in [1, n−1].
//   - Its public key is 02 01 ‖ ML-KEM-1024 key(1568) ‖ P-384 point(97).
//   - enc is the ML-KEM ciphertext(1568) ‖ an ephemeral P-384 point(97).
//   - The KEM secret is SHA3-256(ss_mlkem ‖ ss_p384 ‖ enc's point ‖
//     the recipient's point ‖ "MLKEM1024-P384"), where ss_p384 is the X
//     coordinate.
//   - The HPKE info binds the caller's context and the recipient's key id.
//     The AEAD AAD binds the tag, enc and the caller's AAD.
//
// Nothing calls this yet. The readers and writers switch on all platforms
// together.
public enum PQSealV2 {
    public enum Failure: Error, Equatable {
        case badSeed, badPublicKey, context, aadTooLong, tooLarge
        /// The envelope's tag isn't 02 01: another version or suite, not proof of one.
        case unsupported
        /// Every other way an envelope fails to open, deliberately one case.
        case cannotOpen
    }

    static let version: UInt8 = 0x02
    static let suite: UInt8 = 0x01
    public static let seedLength = 32
    static let mlkemPublicLength = 1568
    static let pointLength = 97
    public static let publicKeyLength = 2 + mlkemPublicLength + pointLength
    static let encLength = 1568 + pointLength
    public static let overhead = 2 + encLength + 16
    static let maxAAD = 1 << 16
    static let maxPlaintext = 16 << 20

    /// The P-384 group order n, big-endian.
    static let p384Order: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xc7, 0x63, 0x4d, 0x81, 0xf4, 0x37, 0x2d, 0xdf, 0x58, 0x1a, 0x0d, 0xb2,
        0x48, 0xb0, 0xa7, 0x7a, 0xec, 0xec, 0x19, 0x6a, 0xcc, 0xc5, 0x29, 0x73,
    ]

    public struct BoxKey {
        public let seed: Data
        let mlkem: MLKEM1024.PrivateKey
        let p384: P384.KeyAgreement.PrivateKey
        /// The tagged public key, 1,667 bytes.
        public let publicKey: Data
    }

    public static func newBoxKey() throws -> BoxKey {
        var seed = Data(count: seedLength)
        let ok = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, seedLength, $0.baseAddress!) }
        guard ok == errSecSuccess else { throw Failure.badSeed }
        return try boxKey(seed: seed)
    }

    public static func boxKey(seed: Data) throws -> BoxKey {
        guard seed.count == seedLength else { throw Failure.badSeed }
        var stream = SHAKE256(seed)
        let (mlkemSeed, scalar) = expandSeed { stream.read($0) }
        do {
            let mlkem = try MLKEM1024.PrivateKey(seedRepresentation: mlkemSeed, publicKey: nil)
            let p384 = try P384.KeyAgreement.PrivateKey(rawRepresentation: scalar)
            var pub = Data([version, suite])
            pub.append(mlkem.publicKey.rawRepresentation)
            pub.append(p384.publicKey.x963Representation)
            return BoxKey(seed: Data(seed), mlkem: mlkem, p384: p384, publicKey: pub)
        } catch {
            throw Failure.badSeed
        }
    }

    /// Reads the ML-KEM seed, then the first P-384 scalar candidate in
    /// [1, n−1], as Go's crypto/hpke does. A rejection is below 2^-190 for a
    /// real seed; the scalar_rejection vectors exercise it with crafted streams.
    static func expandSeed(_ read: (Int) -> Data) -> (mlkemSeed: Data, scalar: Data) {
        let mlkemSeed = read(64)
        while true {
            let candidate = read(48)
            if !candidate.allSatisfy({ $0 == 0 }) && candidate.lexicographicallyPrecedes(p384Order) {
                return (mlkemSeed, candidate)
            }
        }
    }

    /// SHA-256("rastrillo/crypto/v2/key-id" ‖ 00 ‖ public) of a valid box public key.
    public static func keyID(_ publicKey: Data) throws -> Data {
        _ = try parsePublicKey(publicKey)
        return keyIDUnchecked(publicKey)
    }

    public static func isValidPublicKey(_ publicKey: Data) -> Bool {
        (try? parsePublicKey(publicKey)) != nil
    }

    public static func seal(to recipient: Data, context: String, aad: Data = Data(), plaintext: Data) throws -> Data {
        try checkInputs(context: context, aad: aad)
        guard plaintext.count <= maxPlaintext else { throw Failure.tooLarge }
        let (mlkemPub, pointPub) = try parsePublicKey(recipient)
        let ephemeral = P384.KeyAgreement.PrivateKey()
        let kemSecret: Data, kemCiphertext: Data, ecdhSecret: Data
        do {
            let kem = try mlkemPub.encapsulate()
            kemSecret = kem.sharedSecret.withUnsafeBytes { Data($0) }
            kemCiphertext = kem.encapsulated
            ecdhSecret = try ephemeral.sharedSecretFromKeyAgreement(with: pointPub).withUnsafeBytes { Data($0) }
        } catch {
            throw Failure.badPublicKey
        }
        let ephemeralPoint = ephemeral.publicKey.x963Representation
        let enc = kemCiphertext + ephemeralPoint
        let secret = combine(mlkem: kemSecret, p384: ecdhSecret,
                             encPoint: ephemeralPoint, recipientPoint: pointPub.x963Representation)
        let (key, nonce) = schedule(sharedSecret: secret, info: info(context: context, recipient: recipient))
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key),
                                   nonce: AES.GCM.Nonce(data: nonce), authenticating: aeadAAD(enc: enc, aad: aad))
        return Data([version, suite]) + enc + box.ciphertext + box.tag
    }

    /// Refuses in the order Go's OpenV2 does, which rastrillo's vectors pin:
    /// context, AAD length, under two bytes, the tag, the length, then one
    /// opaque failure for everything else.
    public static func open(_ sealed: Data, with key: BoxKey, context: String, aad: Data = Data()) throws -> Data {
        try checkInputs(context: context, aad: aad)
        let bytes = Data(sealed)
        guard bytes.count >= 2 else { throw Failure.cannotOpen }
        guard bytes[0] == version, bytes[1] == suite else { throw Failure.unsupported }
        guard bytes.count >= overhead else { throw Failure.cannotOpen }
        guard bytes.count <= overhead + maxPlaintext else { throw Failure.tooLarge }
        let enc = bytes.subdata(in: 2 ..< 2 + encLength)
        let body = bytes.subdata(in: 2 + encLength ..< bytes.count)
        do {
            let secret = try decapsulate(enc: enc, key: key)
            let (aesKey, nonce) = schedule(sharedSecret: secret, info: info(context: context, recipient: key.publicKey))
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                            ciphertext: body.prefix(body.count - 16), tag: body.suffix(16))
            return try AES.GCM.open(box, using: SymmetricKey(data: aesKey), authenticating: aeadAAD(enc: enc, aad: aad))
        } catch {
            throw Failure.cannotOpen
        }
    }

    /// The KEM's decapsulation. A changed ML-KEM ciphertext gives an unrelated
    /// secret (implicit rejection); a P-384 half that isn't an uncompressed
    /// point on the curve is an error, as in Go.
    static func decapsulate(enc: Data, key: BoxKey) throws -> Data {
        guard enc.count == encLength else { throw Failure.cannotOpen }
        let ct = enc.prefix(1568)
        let point = enc.suffix(pointLength)
        guard point.first == 0x04 else { throw Failure.cannotOpen }
        let ephemeral = try P384.KeyAgreement.PublicKey(x963Representation: point)
        let ecdh = try key.p384.sharedSecretFromKeyAgreement(with: ephemeral)
        let mlkem = try key.mlkem.decapsulate(ct)
        return combine(mlkem: mlkem.withUnsafeBytes { Data($0) }, p384: ecdh.withUnsafeBytes { Data($0) },
                       encPoint: Data(point), recipientPoint: key.p384.publicKey.x963Representation)
    }

    static func combine(mlkem: Data, p384: Data, encPoint: Data, recipientPoint: Data) -> Data {
        var input = mlkem
        input.append(p384)
        input.append(encPoint)
        input.append(recipientPoint)
        input.append(Data("MLKEM1024-P384".utf8))
        return Data(SHA3_256.hash(data: input))
    }

    // MARK: HPKE key schedule (RFC 9180 §5.1, mode_base, no PSK)

    static let suiteID = Data("HPKE".utf8) + Data([0x00, 0x51, 0x00, 0x01, 0x00, 0x02])

    static func extract(salt: Data, label: String, ikm: Data) -> Data {
        // HMAC zero-pads its key, so an empty salt is RFC 5869's zero salt.
        let key = SymmetricKey(data: salt.isEmpty ? Data(count: 32) : salt)
        let labeled = Data("HPKE-v1".utf8) + suiteID + Data(label.utf8) + ikm
        return Data(HMAC<SHA256>.authenticationCode(for: labeled, using: key))
    }

    static func expand(prk: Data, label: String, info: Data, length: Int) -> Data {
        var labeled = Data([UInt8(length >> 8), UInt8(length & 0xff)])
        labeled += Data("HPKE-v1".utf8) + suiteID + Data(label.utf8) + info
        let key = SymmetricKey(data: prk)
        var out = Data(), block = Data(), counter: UInt8 = 1
        while out.count < length {
            block = Data(HMAC<SHA256>.authenticationCode(for: block + labeled + Data([counter]), using: key))
            out += block
            counter += 1
        }
        return out.prefix(length)
    }

    static func schedule(sharedSecret: Data, info: Data) -> (key: Data, nonce: Data) {
        let context = Data([0x00]) + extract(salt: Data(), label: "psk_id_hash", ikm: Data())
            + extract(salt: Data(), label: "info_hash", ikm: info)
        let secret = extract(salt: sharedSecret, label: "secret", ikm: Data())
        return (expand(prk: secret, label: "key", info: context, length: 32),
                expand(prk: secret, label: "base_nonce", info: context, length: 12))
    }

    // MARK: Framing

    static func checkInputs(context: String, aad: Data) throws {
        let bytes = Array(context.utf8)
        guard (1 ... 255).contains(bytes.count), bytes.allSatisfy({ (0x21 ... 0x7e).contains($0) }) else {
            throw Failure.context
        }
        guard aad.count <= maxAAD else { throw Failure.aadTooLong }
    }

    static func parsePublicKey(_ pub: Data) throws -> (MLKEM1024.PublicKey, P384.KeyAgreement.PublicKey) {
        let bytes = Data(pub)
        guard bytes.count == publicKeyLength, bytes[0] == version, bytes[1] == suite else { throw Failure.badPublicKey }
        let point = bytes.suffix(pointLength)
        let mlkem = bytes.subdata(in: 2 ..< 2 + mlkemPublicLength)
        guard point.first == 0x04, passesModulusCheck(mlkem) else { throw Failure.badPublicKey }
        do {
            return (try MLKEM1024.PublicKey(rawRepresentation: mlkem),
                    try P384.KeyAgreement.PublicKey(x963Representation: point))
        } catch {
            throw Failure.badPublicKey
        }
    }

    /// FIPS 203's encapsulation-key check, which CryptoKit's
    /// `MLKEM1024.PublicKey(rawRepresentation:)` doesn't make (rastrillo's
    /// public_keys_refused vectors caught it): the 1,536 bytes before the
    /// 32-byte seed rho are 1,024 twelve-bit coefficients, each below q = 3329.
    static func passesModulusCheck(_ key: Data) -> Bool {
        let b = [UInt8](key)
        guard b.count == mlkemPublicLength else { return false }
        for i in stride(from: 0, to: 1536, by: 3) {
            let low = UInt16(b[i]) | (UInt16(b[i + 1] & 0x0f) << 8)
            let high = UInt16(b[i + 1] >> 4) | (UInt16(b[i + 2]) << 4)
            if low >= 3329 || high >= 3329 { return false }
        }
        return true
    }

    static func keyIDUnchecked(_ pub: Data) -> Data {
        Data(SHA256.hash(data: Data("rastrillo/crypto/v2/key-id\u{0}".utf8) + pub))
    }

    static func framed(_ parts: Data...) -> Data {
        var out = Data()
        for part in parts {
            let n = UInt32(part.count)
            out += Data([UInt8(n >> 24), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]) + part
        }
        return out
    }

    /// "rastrillo/crypto/v2/seal" ‖ 00 ‖ be32 ‖ context ‖ be32(32) ‖ key id
    static func info(context: String, recipient: Data) -> Data {
        Data("rastrillo/crypto/v2/seal\u{0}".utf8) + framed(Data(context.utf8), keyIDUnchecked(recipient))
    }

    /// "rastrillo/crypto/v2/seal-aad" ‖ 00 ‖ be32(2) ‖ 02 01 ‖ be32 ‖ enc ‖ be32 ‖ aad
    static func aeadAAD(enc: Data, aad: Data) -> Data {
        Data("rastrillo/crypto/v2/seal-aad\u{0}".utf8) + framed(Data([version, suite]), enc, aad)
    }
}
