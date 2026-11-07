import CommonCrypto
import CryptoKit
import Foundation

// 🤖 Phrase sign-in, the crypto core — the native twin of
// home/web/static/phrase.js. A generated word phrase that can both SIGN IN
// (prove it's you) and UNLOCK (open the vault), with nothing else.
//
// One deliberately slow stretch (PBKDF2-600k) fans out through HKDF, with
// distinct infos, into three independent values:
//   lookup id  names the account to home (not secret, not reversible)
//   auth key   an Ed25519 key; home holds only its public half
//   KEK        an AES-GCM key that wraps the vault DEK; it never leaves here
// Home never receives the phrase, the seed, the signing key or the KEK. The
// KEK's wrap rides the vault's keys map as one more entry —
//     "phrase/v1": base64url( iv(12) || AES-GCM(KEK, rawDEK) )
// — exactly a passkey wrap's format (HomeCrypto.wrapDEK), under a name no
// other entry can take ("/" never appears in a credential id; "device/" is
// the device wraps'). HomeDeviceKey.kind(of:) reads it as .unknown, so every
// existing native writer already round-trips it.
//
// This is a CROSS-LANGUAGE WIRE CONTRACT: home/test/phrase.vectors.json pins
// the web, the Go server and this file to the same bytes
// (PhraseVectorTests.swift). Nothing here logs, stores or sends anything.
public enum Phrase {
    /// Fixes every parameter below (salt, iterations, infos). A costlier
    /// derivation later is a new version string and a new entry name, never
    /// an edit here.
    public static let version = "eleven-phrase-v1"
    /// The vault keys-map entry the phrase's DEK wrap lives under.
    public static let entry = "phrase/v1"
    public static let iterations: UInt32 = 600_000

    static let infoLookup = "eleven-phrase-lookup"
    static let infoAuth = "eleven-phrase-auth"
    static let infoKEK = "eleven-phrase-kek"
    static let authContext = "eleven-phrase-auth-v1"

    /// What a signature is for: bound into the signed bytes so a login
    /// signature can never be replayed as a register.
    public enum Purpose: String { case login, register }

    // ---- normalising ---------------------------------------------------------

    /// The canonical phrase: NFKC, lowercase (locale-independent), then every
    /// run of whitespace and/or "-" becomes one "-", with none left at either
    /// end. So "Maple Orbit  gravel-Tundra" and "maple-orbit-gravel-tundra"
    /// are one phrase — pasting, typing and password-manager fill all agree.
    ///
    /// "Whitespace" is JavaScript's `\s` set exactly (not Character
    /// .isWhitespace, which differs on U+0085 and U+FEFF), so the web and the
    /// apps can never disagree on what a phrase is.
    public static func normalise(_ text: String) -> String {
        let folded = jsLowercase(text.precomposedStringWithCompatibilityMapping)
        var out = String.UnicodeScalarView()
        var inRun = false
        for s in folded.unicodeScalars {
            if s == "-" || isJSWhitespace(s) {
                if !inRun { out.append("-") }
                inRun = true
            } else {
                out.append(s)
                inRun = false
            }
        }
        // Trim on SCALARS, like JS's /^-|-$/: a String's hasPrefix/removeFirst
        // work on grapheme clusters, so "-" followed by a combining mark
        // (U+0301) would be one Character and survive the trim here while the
        // web drops the "-" — two keys for one phrase.
        if out.first == "-" { out.removeFirst() }
        if out.last == "-" { out.removeLast() }
        return String(out)
    }

    /// JavaScript's String.prototype.toLowerCase: the Unicode default full
    /// lowercase mapping (locale-independent) INCLUDING the one contextual
    /// rule, Final_Sigma — "ΣΑΣ" → "σας". Swift's lowercased() maps every Σ
    /// to σ, which would make a Greek phrase typed in capitals derive
    /// different keys here than on the web.
    static func jsLowercase(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        for (i, s) in scalars.enumerated() {
            if s.value == 0x03A3, finalSigma(scalars, at: i) {
                out.append("\u{03C2}")
            } else {
                out.append(contentsOf: s.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return String(out)
    }

    /// Unicode's Final_Sigma context: preceded by a cased letter (skipping
    /// case-ignorables) and NOT followed by one (likewise).
    private static func finalSigma(_ s: [Unicode.Scalar], at i: Int) -> Bool {
        var j = i - 1
        while j >= 0, s[j].properties.isCaseIgnorable { j -= 1 }
        guard j >= 0, s[j].properties.isCased else { return false }
        var k = i + 1
        while k < s.count, s[k].properties.isCaseIgnorable { k += 1 }
        return !(k < s.count && s[k].properties.isCased)
    }

    /// ECMAScript WhiteSpace + LineTerminator — the scalars `\s` matches.
    static func isJSWhitespace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029,
             0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    // ---- deriving ------------------------------------------------------------

    /// The three values a phrase yields. Hold it only as long as the one
    /// ceremony or unlock needs it; it is never persisted.
    public struct Keys {
        public let lookupID: String
        public let authKey: Curve25519.Signing.PrivateKey
        public let kek: SymmetricKey

        /// The raw 32-byte Ed25519 public key, base64url — what home stores.
        public var publicKey: String { authKey.publicKey.rawRepresentation.base64urlEncodedString() }
    }

    /// Stretch a CANONICAL phrase (normalise first) and derive the three
    /// values. PBKDF2-600k is deliberately slow — it is the whole cost an
    /// offline guesser pays per guess — so call this off the main actor.
    public static func derive(_ canonical: String) throws -> Keys {
        var seed = try stretch(canonical)
        defer { seed.resetBytes(in: 0..<seed.count) }
        return try keys(fromSeed: seed)
    }

    /// PBKDF2-HMAC-SHA256(canonical UTF-8, "eleven-phrase-v1", 600000, 32) —
    /// CommonCrypto, the SealedBranding precedent.
    static func stretch(_ canonical: String) throws -> Data {
        let password = Array(canonical.utf8)
        let salt = Array(version.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { pw in
            pw.withMemoryRebound(to: CChar.self) { pwc in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwc.baseAddress, password.count,
                    salt, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &out, out.count)
            }
        }
        guard status == kCCSuccess else { throw PhraseError.failed(0, "") }
        defer { out.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        return Data(out)
    }

    static func keys(fromSeed seed: Data) throws -> Keys {
        let ikm = SymmetricKey(data: seed)
        func hkdf(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data(),
                                   info: Data(info.utf8), outputByteCount: 32)
        }
        let lookup = hkdf(infoLookup).withUnsafeBytes { Data($0) }.base64urlEncodedString()
        var authSeed = hkdf(infoAuth).withUnsafeBytes { Data($0) }
        // The seed bytes we hold are zeroed once the key is built; CryptoKit
        // keeps its own copy inside the key, dropped with Keys.
        defer { authSeed.resetBytes(in: 0..<authSeed.count) }
        return Keys(lookupID: lookup,
                    authKey: try Curve25519.Signing.PrivateKey(rawRepresentation: authSeed),
                    kek: hkdf(infoKEK))
    }

    // ---- signing ---------------------------------------------------------------

    /// The exact bytes that get signed:
    ///   "eleven-phrase-auth-v1" ‖ 0x00 ‖ purpose ‖ 0x00 ‖ challenge(32) ‖ rpID
    /// The RP ID (the home host) is bound in so a signature can't be replayed
    /// against another home server.
    public static func authMessage(purpose: Purpose, challenge: Data, rpID: String) throws -> Data {
        guard challenge.count == 32 else { throw PhraseError.failed(0, "") }
        var m = Data(authContext.utf8)
        m.append(0)
        m.append(Data(purpose.rawValue.utf8))
        m.append(0)
        m.append(challenge)
        m.append(Data(rpID.utf8))
        return m
    }

    /// Sign a home challenge (base64url of 32 raw bytes) → the 64-byte
    /// Ed25519 signature, base64url. (CryptoKit's Ed25519 signatures may be
    /// randomised; home verifies, it never compares bytes.)
    public static func sign(_ keys: Keys, purpose: Purpose, challengeB64u: String,
                            rpID: String = HomeBase.rpID) throws -> String {
        guard let challenge = Data(base64urlEncoded: challengeB64u) else { throw PhraseError.failed(0, "") }
        let msg = try authMessage(purpose: purpose, challenge: challenge, rpID: rpID)
        return try keys.authKey.signature(for: msg).base64urlEncodedString()
    }

    // ---- the vault wrap ----------------------------------------------------------

    /// The keys-map entry's value — a passkey wrap's exact shape, fresh IV.
    public static func wrap(_ dek: SymmetricKey, kek: SymmetricKey) throws -> String {
        try HomeCrypto.wrapDEK(dek, kek: kek)
    }

    public static func unwrap(_ wrapped: String, kek: SymmetricKey) throws -> SymmetricKey {
        try HomeCrypto.unwrapDEK(wrapped, kek: kek)
    }

    /// Does this keys map carry a phrase wrap? The sealed landing offers
    /// "Use a secure phrase" only when it does (decision 4).
    public static func hasEntry(_ keys: [String: String]) -> Bool {
        !(keys[entry] ?? "").isEmpty
    }

    /// Open a fetched envelope with a phrase: its wrap, unwrapped, must open
    /// the body. Nil when there's no wrap or it doesn't open — the caller
    /// says "didn't match" either way. The wrap opening IS the check; a phrase
    /// wrap can't be forged without the phrase, so the DEK is trusted like a
    /// passkey's.
    public static func open(_ envelope: Data, keys phraseKeys: Keys)
        -> (dek: SymmetricKey, contents: HomeVault.Contents)? {
        guard let map = try? HomeCrypto.unpack(envelope).keys, let wrapped = map[entry],
              let dek = try? unwrap(wrapped, kek: phraseKeys.kek),
              let contents = try? HomeVault.open(envelope, dek: dek) else { return nil }
        return (dek, contents)
    }

    // ---- the vault edits (pure; mirror phrase.js withPhraseWrap/withoutPhrase) ----

    /// Add (or replace) the phrase: its wrap in the keys map, its saved-on
    /// date INSIDE the encrypted object (obj.phrase = { added }) — never in
    /// the clear header. Every other entry and field rides through untouched.
    /// `tag` is the account's password-manager tag (below): set only when
    /// the vault has none — made once, never changed afterwards.
    public static func withPhraseWrap(obj: [String: Any], keys: [String: String], wrap: String,
                                      added: Double, tag: String = "") -> (obj: [String: Any], keys: [String: String]) {
        var obj = obj
        var keys = keys
        obj["phrase"] = ["added": added] as [String: Any]
        if !tag.isEmpty, accountTag(of: obj).isEmpty { obj["accountTag"] = tag }
        keys[entry] = wrap
        return (obj, keys)
    }

    public static func withoutPhrase(obj: [String: Any], keys: [String: String])
        -> (obj: [String: Any], keys: [String: String]) {
        var obj = obj
        var keys = keys
        obj.removeValue(forKey: "phrase")
        keys.removeValue(forKey: entry)
        return (obj, keys)
    }

    // ---- the password-manager username (decision 8, amended) -------------------

    /// "Eleven account · K7QX". A fixed "Eleven account" would let a second
    /// account's phrase overwrite the first in managers that key entries by
    /// username; the tag is random, per account, and means nothing outside
    /// it — it rides INSIDE the encrypted vault (obj.accountTag), made once
    /// and kept by every writer (phrase.js newAccountTag/accountTagOf).
    static let tagAlphabet = Array("ABCDEFGHJKMNPQRSTVWXYZ23456789") // no 0/O, 1/I/L, U

    /// Four uniform characters: bytes ≥ 240 (= 8·30) are discarded, so
    /// `b % 30` carries no modulo bias. `rand` is injectable for tests.
    public static func newAccountTag(_ rand: () -> UInt8 = Phrase.secureByte) -> String {
        var out = ""
        while out.count < 4 {
            let b = rand()
            if b < 240 { out.append(tagAlphabet[Int(b % 30)]) }
        }
        return out
    }

    public static func secureByte() -> UInt8 {
        var b: UInt8 = 0
        precondition(SecRandomCopyBytes(kSecRandomDefault, 1, &b) == errSecSuccess,
                     "Phrase: the system random source failed")
        return b
    }

    /// The vault's tag (^[A-Z0-9]{4}$), or "" when it has none or a bad one.
    public static func accountTag(of obj: [String: Any]) -> String {
        guard let t = obj["accountTag"] as? String, t.unicodeScalars.count == 4,
              t.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) })
        else { return "" }
        return t
    }

    /// The hidden username the save step files the phrase under.
    public static func username(tag: String) -> String {
        let base = PhraseCopy.t("save.username")
        return tag.isEmpty ? base : base + " · " + tag
    }

    /// The phrase's saved-on time (epoch ms), 0 when unknown.
    public static func addedAt(obj: [String: Any]) -> Double {
        ((obj["phrase"] as? [String: Any])?["added"] as? NSNumber)?.doubleValue ?? 0
    }

    // ---- test-only fingerprint -----------------------------------------------------

    /// kek_check from the vectors: SHA-256("eleven-phrase-kek-check" ‖ raw
    /// KEK), first 16 bytes, base64url. Identifies a KEK, never reveals one.
    static func kekCheck(_ kek: SymmetricKey) -> String {
        var h = SHA256()
        h.update(data: Data("eleven-phrase-kek-check".utf8))
        kek.withUnsafeBytes { h.update(bufferPointer: $0) }
        return Data(h.finalize()).prefix(16).base64urlEncodedString()
    }
}
