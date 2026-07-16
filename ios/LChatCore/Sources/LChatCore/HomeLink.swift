import CryptoKit
import Foundation

// 🤖 Sign-in-a-new-device links (home/devicelink.go): the whole-account
// counterpart of a per-space add-device link, for the member whose passkey no
// provider on this machine can reach. A signed-in device wraps its account
// session {v, dek, credId} under a one-time secret T and hands the server
// only ciphertext; a new device pastes the link, proves knowledge of T, and
// receives the payload plus a fresh device token of its own. T rides the
// link's #fragment ("h1.<T>") and never reaches any server.
//
// Byte-compatible with home/web/static/homelink.js — the web mints, this side
// consumes (and mints too) — so the derivations are pinned cross-platform:
// home/test/homelink.test.mjs and HomeLinkVectorTests.swift assert the same
// vector. If either side drifts, fix the implementation, not the vector.
public enum HomeLink {
    public static let fragmentPrefix = "h1."
    public static let linkPath = "/link"

    public struct Derived {
        public let id: String          // the server's lookup handle (b64url)
        public let wrapKey: SymmetricKey
        public let claimSecret: String // proves knowledge of T at claim time
        public let claimHash: String   // what the minter hands the server
    }

    /// The sealed link payload — the session shape a new device needs. The
    /// vault itself stays where it is; only the key + credential id travel.
    public struct Payload: Codable, Equatable {
        public var v: Int
        public var dek: String    // b64url raw DEK bytes
        public var credId: String
        public init(v: Int = 1, dek: String, credId: String) {
            self.v = v
            self.dek = dek
            self.credId = credId
        }
    }

    public enum HomeLinkError: Error { case badLink, badPayload }

    // ---- fragment codec ------------------------------------------------------

    /// A fresh 128-bit link secret.
    public static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64urlEncodedString()
    }

    public static func buildFragment(_ tB64: String) -> String { fragmentPrefix + tB64 }

    /// Accepts a whole URL, a bare fragment (with or without "#"), or a naked
    /// "h1.<T>" paste; nil when it isn't a sign-in link.
    public static func parse(_ raw: String) -> String? {
        var f = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = f.firstIndex(of: "#") { f = String(f[f.index(after: hash)...]) }
        guard f.hasPrefix(fragmentPrefix) else { return nil }
        let t = String(f.dropFirst(fragmentPrefix.count))
        guard t.count >= 16, t.count <= 64,
              t.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return t
    }

    // ---- derivations (HKDF-SHA256, ikm = raw T bytes, empty salt) -------------

    static func hkdf(_ tB64: String, info: String) throws -> Data {
        guard let t = Data(base64urlEncoded: tB64) else { throw HomeLinkError.badLink }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: t),
            salt: Data(),
            info: Data(info.utf8),
            outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func derive(_ tB64: String) throws -> Derived {
        let id = try hkdf(tB64, info: "eleven-homelink-id").base64urlEncodedString()
        let wrapKey = SymmetricKey(data: try hkdf(tB64, info: "eleven-homelink-wrap"))
        let claimSecret = try hkdf(tB64, info: "eleven-homelink-claim").base64urlEncodedString()
        let claimHash = SHA256.hash(data: Data(claimSecret.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Derived(id: id, wrapKey: wrapKey, claimSecret: claimSecret, claimHash: claimHash)
    }

    // ---- payload seal/open -----------------------------------------------------

    public static func sealPayload(_ payload: Payload, wrapKey: SymmetricKey) throws -> String {
        let json = try JSONEncoder().encode(payload)
        return try HomeCrypto.encryptBytes(key: wrapKey, json).base64urlEncodedString()
    }

    public static func openPayload(_ wrappedB64: String, wrapKey: SymmetricKey) throws -> Payload {
        guard let wrapped = Data(base64urlEncoded: wrappedB64) else { throw HomeLinkError.badPayload }
        let json = try HomeCrypto.decryptBytes(key: wrapKey, wrapped)
        return try JSONDecoder().decode(Payload.self, from: json)
    }

    // ---- the two halves ---------------------------------------------------------

    /// Mint a sign-in link from this (signed-in) device: wrap the session,
    /// hand the server the ciphertext, return the link to show/share.
    public static func mint(session: HomeSession, client: HomeClient = HomeClient()) async throws -> URL {
        let t = randomSecret()
        let d = try derive(t)
        let wrapped = try sealPayload(
            Payload(dek: session.dekB64, credId: session.credentialID),
            wrapKey: d.wrapKey)
        try await client.mintDeviceLink(token: session.token, id: d.id,
                                        wrapped: wrapped, claimHash: d.claimHash)
        guard let url = URL(string: client.base.absoluteString + linkPath + "#" + buildFragment(t)) else {
            throw HomeLinkError.badLink
        }
        return url
    }

    /// Consume a pasted link on the new device: claim, unwrap, and return the
    /// ready-to-store session. The caller runs the normal vault restore with it.
    public static func consume(_ raw: String, client: HomeClient = HomeClient()) async throws -> HomeSession {
        guard let t = parse(raw) else { throw HomeLinkError.badLink }
        let d = try derive(t)
        let claimed = try await client.claimDeviceLink(id: d.id, claim: d.claimSecret)
        let payload = try openPayload(claimed.wrapped, wrapKey: d.wrapKey)
        guard let dekRaw = Data(base64urlEncoded: payload.dek), dekRaw.count == 32 else {
            throw HomeLinkError.badPayload
        }
        return HomeSession(token: claimed.token, credentialID: payload.credId,
                           dek: SymmetricKey(data: dekRaw))
    }
}
