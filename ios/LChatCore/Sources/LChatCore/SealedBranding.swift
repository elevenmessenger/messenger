import CommonCrypto
import Foundation

// Sealed instance branding — the native rendering path (docs/no-plaintext.md).
//
// A sealed instance stores its branding (name, description, admin identity,
// photo) as ciphertext under a short link-carried branding key B. Members
// don't need a link: a copy of B rides `/api/group`'s member read sealed
// under the *instance key*, which every member device can unwrap. This file
// is the whole native pipeline: PBKDF2 B → AES key (byte-compatible with
// crypto.js `deriveBrandingKey` — the pinned vector in test/crypto.test.mjs
// and SealedBrandingTests must both pass forever), the blob shapes, and the
// resolver that bootstraps + Keychain-caches B per instance.

/// The decrypted branding set — field names match the web blob exactly.
public struct SealedBranding: Codable, Sendable {
    public var name: String?
    public var description: String?
    public var admin_name: String?
    public var admin_email: String?
    public var avatar_alt: String?
    public var avatar_mime: String?
}

public enum SealedBrandingCrypto {
    /// crypto.js BRANDING_KDF_ITERATIONS — changing this bricks every sealed
    /// blob at rest; the pinned-vector tests exist to make that loud.
    public static let kdfIterations: UInt32 = 600_000

    /// PBKDF2-SHA256(B, salt) → the AES-GCM-256 branding key. CommonCrypto
    /// because CryptoKit has no PBKDF2 (and the web can't have Argon2 without
    /// a build step — see docs/no-plaintext.md § KDF).
    public static func deriveKey(b: String, saltB64url: String) throws -> GroupKey {
        guard !b.isEmpty, let salt = Data(base64urlEncoded: saltB64url), !salt.isEmpty else {
            throw CryptoError.badKey
        }
        var out = Data(count: 32)
        let status = out.withUnsafeMutableBytes { (outPtr: UnsafeMutableRawBufferPointer) in
            salt.withUnsafeBytes { (saltPtr: UnsafeRawBufferPointer) in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    b, b.utf8.count,
                    saltPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    kdfIterations,
                    outPtr.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
        guard status == kCCSuccess else { throw CryptoError.badKey }
        return try GroupKey(rawKey: out)
    }

    /// 🤖 A new B, as crypto.js `mintBrandingKey` makes one: 10 of these, 50 bits.
    /// `randomElement` draws evenly from the system's secure random numbers.
    static func newB() -> String {
        String((0..<10).map { _ in "abcdefghijklmnopqrstuvwxyz234567".randomElement()! })
    }
}

/// The member read's sealed-branding fields (`/api/group?token=…`).
public struct SealedBrandingRead: Decodable, Sendable {
    public let sealed: Bool?
    public let branding_blob: String?
    public let branding_salt: String?
    public let branding_key_sealed: String?
}

public enum SealedBrandingResolver {
    /// The instance-key copy of B: web stores `encrypt(instanceKey, {b})`.
    private struct WrappedB: Codable { let b: String }
    private struct CachedB: Codable { let b: String }

    /// Keyed by full origin, not bare host — two dev instances on
    /// localhost:8081/8082 must not ping-pong each other's cache.
    private static func cacheAccount(forOrigin origin: String) -> String {
        "branding-b:" + origin
    }

    /// Drop the cached B for an instance — call when the user removes the
    /// space from this device (B opens the publicly-served avatar ciphertext,
    /// so it must not outlive membership on this device).
    public static func clearCache(origin: String) {
        Keychain.clear(account: cacheAccount(forOrigin: origin))
    }

    /// 🤖 This device's copy of B, "" when it has none, for an admin's changes
    /// (SpaceBranding.swift).
    static func kept(origin: String) -> String { Keychain.load(CachedB.self, account: cacheAccount(forOrigin: origin))?.b ?? "" }
    static func keep(_ b: String, origin: String) { _ = Keychain.save(CachedB(b: b), account: cacheAccount(forOrigin: origin)) }

    /// Opens a sealed instance's branding for a signed-in member: fetches the
    /// member group read, resolves B (Keychain cache first, else the
    /// instance-key copy — unwrapped with the member's private key), derives,
    /// and decrypts. A stale cached B (the admin re-sealed under a fresh key)
    /// falls back to the instance-key copy and repairs the cache, mirroring
    /// the web's bootstrapBranding. Returns nil when the instance isn't
    /// sealed or nothing decrypts — callers keep their generic fallback.
    ///
    /// COSTLY: an authed GET plus a 600k-iteration PBKDF2 (~0.1–0.5 s CPU).
    /// Callers must latch the result — never call this per socket frame.
    public static func open(api: LChatAPI, userPrivPkcs8B64: String) async -> (branding: SealedBranding, key: GroupKey)? {
        guard let read = await api.sealedBrandingRead(),
              read.sealed == true,
              let blob = read.branding_blob, !blob.isEmpty,
              let salt = read.branding_salt, !salt.isEmpty else { return nil }

        let account = cacheAccount(forOrigin: api.baseURL.absoluteString)
        if let cached = Keychain.load(CachedB.self, account: account),
           let opened = decrypt(blob: blob, b: cached.b, salt: salt) {
            return opened
        }
        // No usable cache: unwrap the current B from the instance-key copy.
        guard let keySealed = read.branding_key_sealed, !keySealed.isEmpty,
              let wrappedIK = await api.instanceKeyWrapped(),
              let rawIK = try? ECIES.unwrap(wrappedB64: wrappedIK, privPkcs8B64: userPrivPkcs8B64),
              let ik = try? GroupKey(rawKey: rawIK),
              let wrapped = try? ik.decryptJSON(WrappedB.self, blob: keySealed),
              let opened = decrypt(blob: blob, b: wrapped.b, salt: salt) else { return nil }
        _ = Keychain.save(CachedB(b: wrapped.b), account: account)
        return opened
    }

    /// 🤖 B itself, for a link into a sealed space: whoever opens it has no key
    /// yet, so it rides in the link's #fragment. "" when the space isn't sealed.
    static func linkKey(api: LChatAPI, userPrivPkcs8B64: String) async -> String {
        guard await open(api: api, userPrivPkcs8B64: userPrivPkcs8B64) != nil else { return "" }
        return kept(origin: api.baseURL.absoluteString)
    }

    private static func decrypt(blob: String, b: String, salt: String) -> (branding: SealedBranding, key: GroupKey)? {
        guard let key = try? SealedBrandingCrypto.deriveKey(b: b, saltB64url: salt),
              let branding = try? key.decryptJSON(SealedBranding.self, blob: blob) else { return nil }
        return (branding, key)
    }
}

public extension LChatAPI {
    /// The sealed-branding fields of the member group read; nil off-network.
    func sealedBrandingRead() async -> SealedBrandingRead? {
        try? await getJSON("/api/group", SealedBrandingRead.self, authed: true)
    }

    /// The sealed photo, decrypted: /api/server-avatar serves base64url
    /// `iv||ct` text under the sealed content type; only a branding-key
    /// holder can turn it back into image bytes.
    func serverAvatarSealed(key: GroupKey) async -> Data? {
        guard let url = URL(string: "/api/server-avatar", relativeTo: baseURL),
              let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Type") == "application/vnd.lchat.sealed",
              let text = String(data: data, encoding: .utf8),
              let sealed = Data(base64urlEncoded: text)
        else { return nil }
        return try? key.decryptBytes(sealed)
    }
}
