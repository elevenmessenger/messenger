import CryptoKit
import Foundation

// 🤖 Approve from a device you already use — the wire helpers, twin of
// home/web/static/approvals.js (the relay is home/approvals.go; the threat
// analysis is docs/accounts-and-recovery.md § Approve from another device).
// Pinned to the SAME vector file the web runs (home/test/approve.vectors.json,
// ApproveVectorTests), so the native approve/consume UI — a follow-up — only
// has to drive the relay's HTTP steps with these. Nothing here talks to the
// network or holds state.
//
//   commit = SHA-256("eleven-approve-commit-v1" ‖ pubN ‖ nonceN)
//   code   = uint32be(SHA-256("eleven-approve-sas-v1" ‖ pubN ‖ nonceN ‖ pubA ‖ nonceA)[0..<4]) mod 1e6
//   label  = ECIES.seal(utf8 name → pubA)
//   wrap   = pubA(65) ‖ iv ‖ AES-GCM(HKDF(ECDH(privA, pubN), "", "lchat-thread-wrap"), rawDEK)
//
// The new device MUST check the wrap's first 65 bytes are the pubA its code
// covered (openHandover does) — that's what stops the relay handing it a key
// of its own choosing.
public enum HomeApproval {
    private static let info = Data("lchat-thread-wrap".utf8)

    private static func sha256(_ label: String, _ parts: [Data]) -> Data {
        var h = SHA256()
        h.update(data: Data(label.utf8))
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    public static func commit(pubN: Data, nonceN: Data) -> Data {
        sha256("eleven-approve-commit-v1", [pubN, nonceN])
    }

    /// The 6 digits from a digest's first four bytes (big-endian), zero-padded.
    public static func code(fromDigest d: Data) -> String {
        let b = [UInt8](d.prefix(4))
        guard b.count == 4 else { return "000000" }
        let n = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        return String(format: "%06u", n % 1_000_000)
    }

    public static func code(pubN: Data, nonceN: Data, pubA: Data, nonceA: Data) -> String {
        code(fromDigest: sha256("eleven-approve-sas-v1", [pubN, nonceN, pubA, nonceA]))
    }

    /// "123 456" — grouped for comparing on two screens.
    public static func formatted(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return String(code.prefix(3)) + " " + String(code.suffix(3))
    }

    /// The new device's name, sealed to the approver's key.
    public static func sealLabel(_ label: String, pubAB64: String) throws -> String {
        try ECIES.seal(bytes: Data(label.utf8), recipientPubB64: pubAB64)
    }

    /// The approver opens the new device's name; "A browser" when it can't.
    public static func openLabel(_ sealedB64: String, privA: P256.KeyAgreement.PrivateKey) -> String {
        guard let raw = try? ECIES.unwrapBytes(wrappedB64: sealedB64, priv: privA),
              let s = String(data: raw, encoding: .utf8) else { return "A browser" }
        let cleaned = s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) &&
            !(0x200B...0x200F).contains($0.value) && !(0x202A...0x202E).contains($0.value) &&
            !(0x2066...0x2069).contains($0.value) }
        let t = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "A browser" : String(t.prefix(60))
    }

    /// The approver: the DEK to the new device's key, FROM the approver's own
    /// committed key (so the wrap's first 65 bytes are pubA).
    public static func wrapForNewDevice(dek: SymmetricKey, pubN: Data,
                                        privA: P256.KeyAgreement.PrivateKey) throws -> String {
        let recipient = try P256.KeyAgreement.PublicKey(x963Representation: pubN)
        let shared = try privA.sharedSecretFromKeyAgreement(with: recipient)
        let aes = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info,
                                                 outputByteCount: 32)
        let raw = dek.withUnsafeBytes { Data($0) }
        guard let combined = try AES.GCM.seal(raw, using: aes).combined else { throw CryptoError.sealFailed }
        var out = Data(privA.publicKey.x963Representation)
        out.append(combined)
        return out.base64urlEncodedString()
    }

    public enum HandoverError: Error { case notFromApprover, notAVaultKey }

    /// The new device: refuse any wrap not made from the pubA the code
    /// covered, then unwrap the DEK with the one-exchange private key.
    public static func openHandover(wrapB64: String, privN: P256.KeyAgreement.PrivateKey,
                                    pubA: Data) throws -> SymmetricKey {
        guard let wrap = Data(base64urlEncoded: wrapB64), wrap.count > 65,
              wrap.prefix(65) == pubA else { throw HandoverError.notFromApprover }
        let raw = try ECIES.unwrapBytes(wrappedB64: wrapB64, priv: privN)
        guard raw.count == 32 else { throw HandoverError.notAVaultKey }
        return SymmetricKey(data: raw)
    }
}
