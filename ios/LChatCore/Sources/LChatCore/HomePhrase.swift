import CryptoKit
import Foundation

// 🤖 Phrase sign-in against home (home/phrase.go) — the native twin of
// home/web/static/phraseauth.js plus the vault edits home.js does around it.
// Each ceremony is two round trips: begin mints a 32-byte challenge for one
// purpose, and the phrase's Ed25519 key signs it (Phrase binds the purpose
// and this home's host into the signed bytes). Home gets the lookup id, the
// PUBLIC key and signatures — never the phrase, the signing key or the KEK.
//
// Registering or removing a phrase is ADDING/REMOVING A WAY IN, so it takes
// the link token AND a fresh ceremony proof (a token alone never may), and it
// rides the vault write that carries (or drops) the "phrase/v1" wrap — one
// server step, so a phrase can never sign in without unlocking or vice versa.

/// What a phrase call can come back with — a machine code the UI maps to the
/// signed-off copy (server text is never shown raw for these).
public enum PhraseError: Error, Equatable {
    /// Wrong or unknown phrase — one answer for both, on purpose.
    case notMatched
    /// 429: home braked this — wait a minute.
    case rateLimited
    /// The ceremony proof lapsed (or was never there): confirm it's you again.
    case confirm
    /// The proof was minted by a different account than the signed-in one.
    case wrongAccount
    /// 409 version conflict: another device saved first (re-read, re-apply).
    case vaultChanged
    /// 409: the lookup id is another account's (a bug or an attack).
    case phraseTaken
    /// No saved vault yet — a phrase is only ever made where one exists.
    case notSaved
    /// Removing it would leave nothing in the vault that can open the spaces
    /// (the local guard — the devices rule).
    case lastWayIn
    /// 409 "last way": removing it would leave no way into the ACCOUNT at
    /// all (home's last-method guard) — a different fix, so different words.
    case lastMethod
    /// 404 from remove: home has no phrase on this account (already gone).
    case noPhrase
    case failed(Int, String)

    /// The member-facing line for a make failure (home.js's words).
    public var saveMessage: String {
        switch self {
        case .confirm: return "That took a little while — confirm it’s you again, then make your phrase."
        case .wrongAccount: return Self.wrongAccountLine
        case .phraseTaken: return "That phrase can’t be used — go back and swap a word."
        case .notSaved: return "Your spaces aren’t saved yet — save one first, then make your phrase."
        case .lastWayIn: return Self.lastWayInLine
        case .lastMethod: return Self.lastMethodLine
        case .rateLimited: return PhraseCopy.t("signin.rateLimited")
        case .notMatched: return PhraseCopy.t("signin.notMatched")
        case .vaultChanged, .failed, .noPhrase: return "Couldn’t save your phrase — try again."
        }
    }

    /// The member-facing line for a remove failure (home.js doRemovePhrase).
    public var removeMessage: String {
        switch self {
        case .confirm: return "That took a little while — confirm it’s you again, then remove it."
        case .wrongAccount: return Self.wrongAccountLine
        case .lastWayIn: return Self.lastWayInLine
        case .lastMethod: return Self.lastMethodLine
        case .rateLimited: return PhraseCopy.t("signin.rateLimited")
        default: return "Couldn’t remove it."
        }
    }

    static let wrongAccountLine = "That confirmation was for a different account. Confirm it’s you with the account you’re signed in to."
    /// The vault guard (home.js startRemovePhrase / doRemovePhrase).
    public static let lastWayInLine = "That’s the only thing that can open your spaces — add another way to unlock before removing it."
    /// Home's last-method guard (home.js doRemovePhrase's "last-method").
    static let lastMethodLine = "That’s the last way into your account — add another way to sign in before removing it."
}

extension HomeClient {
    public struct PhraseBegin: Decodable { public let session: String; public let challenge: String }
    public struct PhraseLogin: Decodable { public let token: String; public let proof: String? }

    /// POST /api/phrase/begin — a fresh challenge for one purpose.
    func phraseBegin(_ purpose: Phrase.Purpose) async throws -> PhraseBegin {
        let data = try await phraseCall("/api/phrase/begin", body: ["purpose": purpose.rawValue])
        return try JSONDecoder().decode(PhraseBegin.self, from: data)
    }

    /// Sign in with a derived phrase: { token, proof } — exactly what every
    /// other door answers, so the caller lands it the same way.
    public func phraseLogin(_ keys: Phrase.Keys, rpID: String = HomeBase.rpID) async throws -> PhraseLogin {
        let b = try await phraseBegin(.login)
        let sig = try Phrase.sign(keys, purpose: .login, challengeB64u: b.challenge, rpID: rpID)
        let data = try await phraseCall("/api/phrase/login", session: b.session,
                                        body: ["lookup_id": keys.lookupID, "sig": sig])
        return try JSONDecoder().decode(PhraseLogin.self, from: data)
    }

    /// Make the phrase this account's (replacing any earlier one) in the same
    /// step as the vault write that carries its wrap. Answers the vault's new
    /// version. `fresh`: the blob is a new list that replaces a locked one,
    /// which home holds for 30 days (StartFresh.swift).
    public func phraseRegister(_ keys: Phrase.Keys, token: String, proof: String, blob: Data,
                               ifMatch: String, fresh: Bool = false,
                               rpID: String = HomeBase.rpID) async throws -> String {
        let b = try await phraseBegin(.register)
        let sig = try Phrase.sign(keys, purpose: .register, challengeB64u: b.challenge, rpID: rpID)
        let data = try await phraseCall(fresh ? "/api/phrase/fresh" : "/api/phrase/register", session: b.session,
                                        token: token, proof: proof, body: [
            "lookup_id": keys.lookupID,
            "pubkey": keys.publicKey,
            "sig": sig,
            "version": Phrase.version,
            "blob": blob.base64urlEncodedString(),
            "if_match": ifMatch,
        ])
        return try Self.version(data)
    }

    /// Retire the account's phrase with the vault write that drops its wrap.
    public func phraseRemove(token: String, proof: String, blob: Data, ifMatch: String) async throws -> String {
        let data = try await phraseCall("/api/phrase/remove", token: token, proof: proof,
                                        body: ["blob": blob.base64urlEncodedString(), "if_match": ifMatch])
        return try Self.version(data)
    }

    private static func version(_ data: Data) throws -> String {
        struct R: Decodable { let version: JSONValueString }
        return try JSONDecoder().decode(R.self, from: data).version.value
    }

    private func phraseCall(_ path: String, session: String? = nil, token: String? = nil,
                            proof: String? = nil, body: [String: String]) async throws -> Data {
        var comps = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        if let session { comps.queryItems = [URLQueryItem(name: "session", value: session)] }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let proof { req.setValue(proof, forHTTPHeaderField: "X-Ceremony-Proof") }
        req.httpBody = try JSONEncoder().encode(body)
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw PhraseError.failed(0, "")
        }
        if let token { HomeRemoval.heard(resp, token: token) }
        guard let http = resp as? HTTPURLResponse else { throw PhraseError.failed(0, "") }
        if (200..<300).contains(http.statusCode) { return data }
        throw Self.phraseError(status: http.statusCode,
                               text: String(data: data, encoding: .utf8) ?? "")
    }

    /// Status + body → the machine code (phraseauth.js's mapping, plus the
    /// 403 a proof from another account earns).
    static func phraseError(status: Int, text: String) -> PhraseError {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch status {
        case 429: return .rateLimited
        case 401 where t.contains("didn") && t.contains("match"): return .notMatched
        case 401 where t.contains("confirm"): return .confirm
        case 403: return .wrongAccount
        case 409 where t.contains("version conflict"): return .vaultChanged
        case 409 where t.contains("already in use"): return .phraseTaken
        case 409 where t.contains("last way"): return .lastMethod
        case 404: return .noPhrase
        default: return .failed(status, text)
        }
    }
}

// ---- the ceremony-proof pocket ---------------------------------------------------

/// 🤖 The latest ceremony proof a sign-in minted (HomeAuth.Result.proof,
/// AnchorFinish.proof, a phrase login), kept IN MEMORY ONLY with its expiry —
/// the web's sessionStorage pocket (home.js noteProof/freshProof), minus the
/// persistence: a proof is a 5-minute "you just proved it's you", never
/// worth writing down. Adding or removing a phrase spends one; a link token
/// alone never may.
/// Lock-guarded rather than actor-bound so sign-out's wipe (AppReset, any
/// thread) can empty it too.
public enum HomeCeremonyProof {
    /// stateless.go's ceremonyWindow.
    public static let lifetime: TimeInterval = 5 * 60
    /// A make-a-phrase card opens only with at least this much proof left,
    /// so making one never outlives it (home.js PHRASE_PROOF_MIN_MS).
    public static let minimumForMaking: TimeInterval = 3 * 60

    private static let lock = NSLock()
    nonisolated(unsafe) private static var held: (proof: String, expires: Date)?

    /// Keep a freshly minted proof (nil/empty ignored).
    public static func note(_ proof: String?, now: Date = Date()) {
        guard let proof, !proof.isEmpty else { return }
        lock.withLock { held = (proof, now.addingTimeInterval(lifetime)) }
    }

    /// The proof when it has at least `minimum` left, else nil.
    public static func fresh(minimum: TimeInterval = 0, now: Date = Date()) -> String? {
        lock.withLock {
            guard let held, held.expires.timeIntervalSince(now) > minimum else { return nil }
            return held.proof
        }
    }

    public static func drop() { lock.withLock { held = nil } }
}

// ---- the vault side ----------------------------------------------------------------

extension HomeSync {
    /// Whole epoch ms, like the web's Date.now() — a fractional value would
    /// serialise as 1762…123.456 in obj.phrase.added, unlike every other writer.
    private static var nowMS: Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

    /// Derive off the caller's actor — PBKDF2-600k takes a noticeable beat
    /// and must never stall the main thread.
    public static func derivePhrase(_ canonical: String) async throws -> Phrase.Keys {
        try await Task.detached(priority: .userInitiated) { try Phrase.derive(canonical) }.value
    }

    /// What a sealed vault offers besides approving from a device — read from
    /// the cleartext keys map (no DEK needed): a phrase wrap (decision 4 —
    /// show "Use a secure phrase" only when one exists) and a key in a
    /// password manager (a passkey wrap).
    public struct SealedOptions: Equatable {
        public let phrase: Bool
        public let passwordManager: Bool
    }

    public static func sealedOptions(token: String, client: HomeClient = HomeClient()) async -> SealedOptions {
        async let anchorList = try? client.anchors(token: token)
        guard let fetch = try? await client.fetchBlob(token: token),
              let keys = try? HomeCrypto.unpack(fetch.bytes).keys else {
            _ = await anchorList
            return SealedOptions(phrase: false, passwordManager: false)
        }
        // Home's listing is the truth that a phrase exists; the wrap is what
        // makes it able to open THIS vault — offer it only with both.
        let serverHas = Self.serverHasPhrase(await anchorList ?? [])
        return SealedOptions(phrase: serverHas && Phrase.hasEntry(keys),
                             passwordManager: keys.keys.contains { HomeDeviceKey.kind(of: $0) == .passkey })
    }

    /// GET /api/anchors lists {kind:"phrase", id:"phrase"} when the account
    /// has one (home/anchors.go) — the server's truth, not the vault's guess.
    public static func serverHasPhrase(_ anchors: [HomeClient.AnchorEntry]) -> Bool {
        anchors.contains { $0.kind == "phrase" }
    }

    /// The sealed landing's phrase unlock: open THIS account's stored vault
    /// with the phrase — no phrase ceremony; the wrap opening is the check.
    /// Throws .notMatched for a phrase that doesn't open it.
    public static func unlockWithPhrase(_ keys: Phrase.Keys, token: String,
                                        client: HomeClient = HomeClient())
        async throws -> (dek: SymmetricKey, contents: HomeVault.Contents) {
        let fetched: HomeClient.BlobFetch?
        do { fetched = try await client.fetchBlob(token: token) } catch { throw PhraseError.failed(0, "") }
        guard let fetch = fetched, let opened = Phrase.open(fetch.bytes, keys: keys) else {
            throw PhraseError.notMatched
        }
        HomeDeviceKey.trust(opened.dek) // a phrase wrap can't be forged without the phrase
        return opened
    }

    /// The vault's phrase + password-manager facts for "Ways to unlock".
    public struct UnlockWays {
        public var rows: [HomeDeviceRemoval.Row]
        public var passwordManager: [PasswordManagerKey]
        public var hasPhrase: Bool
        /// Epoch ms; 0 = unknown (an older writer).
        public var phraseAdded: Double
        /// Entries none of the three groups can name — a newer build's kinds.
        public var others: Int
        /// The vault exists (version ≠ "0"): a phrase may be made.
        public var saved: Bool
        /// Total keys-map entries — the remove guard's "something else opens".
        public var unlockCount: Int
        /// 🤖 Something other than device keys opens them (HomeDeviceKey).
        public var beyondDevices = false
    }

    public struct PasswordManagerKey: Identifiable, Equatable {
        public let id: String
        public let label: String
        /// Its wrap is in the vault (it opens the spaces) vs sign-in only.
        public let opens: Bool
    }

    /// Every way the saved spaces open, grouped like the web's Ways to unlock:
    /// devices (their own wraps), keys in a password manager (the account's
    /// passkeys, each marked by whether it carries a wrap), and the phrase.
    public static func unlockWays(session: HomeSession? = HomeSessionStore.load(),
                                  client: HomeClient = HomeClient()) async throws -> UnlockWays {
        guard let session, let dek = session.dek else {
            return UnlockWays(rows: [], passwordManager: [], hasPhrase: false, phraseAdded: 0,
                              others: 0, saved: false, unlockCount: 0)
        }
        let anchors = try? await client.anchors(token: session.token)
        guard let fetch = try await client.fetchBlob(token: session.token) else {
            return UnlockWays(rows: [], passwordManager: passwordManagerKeys(anchors: anchors ?? [], keys: [:], obj: [:]),
                              hasPhrase: serverHasPhrase(anchors ?? []), phraseAdded: 0, others: 0, saved: false, unlockCount: 0)
        }
        let obj = try HomeVault.openRawObject(fetch.bytes, dek: dek)
        let keys = try HomeCrypto.unpack(fetch.bytes).keys
        return unlockWays(obj: obj, keys: keys, anchors: anchors, currentID: HomeDeviceKey.load()?.id ?? "",
                          version: fetch.version)
    }

    /// The pure grouping (unit-tested). `anchors` nil = the listing didn't
    /// load; only then does the vault's wrap stand in for home's truth.
    static func unlockWays(obj: [String: Any], keys: [String: String], anchors: [HomeClient.AnchorEntry]?,
                           currentID: String, version: String) -> UnlockWays {
        let rows = HomeDeviceRemoval.rows(obj: obj, keys: keys, currentID: currentID)
        let others = keys.keys.filter { HomeDeviceKey.kind(of: $0) == .unknown && $0 != Phrase.entry }.count
        return UnlockWays(rows: rows,
                          passwordManager: passwordManagerKeys(anchors: anchors ?? [], keys: keys, obj: obj),
                          hasPhrase: anchors.map(serverHasPhrase) ?? Phrase.hasEntry(keys),
                          phraseAdded: Phrase.addedAt(obj: obj),
                          others: others,
                          saved: version != "0",
                          unlockCount: keys.count,
                          beyondDevices: HomeDeviceKey.hasWayInBeyondDevices(keys, livePasskeys: livePasskeys(anchors)))
    }

    static func passwordManagerKeys(anchors: [HomeClient.AnchorEntry], keys: [String: String],
                                    obj: [String: Any]) -> [PasswordManagerKey] {
        var ids: [String] = anchors.filter { $0.kind == "passkey" }.map(\.id)
        for k in keys.keys.sorted() where HomeDeviceKey.kind(of: k) == .passkey && !ids.contains(k) { ids.append(k) }
        let methods = (obj["methods"] as? [String: Any]) ?? [:]
        return ids.map { id in
            let label = ((methods["passkey/" + id] as? [String: Any])?["label"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "A key in your password manager"
            return PasswordManagerKey(id: id, label: label, opens: keys[id] != nil)
        }
    }

    /// Make (or replace) the phrase: wrap the DEK under its KEK and register
    /// it WITH the vault write that carries the wrap (one server step). Re-read
    /// and re-applied on a save race, so another device's save is never lost.
    /// `proof` must be fresh (HomeCeremonyProof) — a link token alone never may.
    /// `tag` is the password-manager tag the save step showed
    /// (phraseAccountTag); a vault that already has one keeps it.
    @discardableResult
    public static func registerPhrase(_ keys: Phrase.Keys, proof: String, tag: String,
                                      session: HomeSession? = HomeSessionStore.load(),
                                      client: HomeClient = HomeClient()) async throws -> String {
        guard let session, let dek = session.dek else { throw PhraseError.notSaved }
        let wrap = try Phrase.wrap(dek, kek: keys.kek)
        for _ in 0..<3 {
            let fetched: HomeClient.BlobFetch?
            do { fetched = try await client.fetchBlob(token: session.token) } catch { throw PhraseError.failed(0, "") }
            guard let fetch = fetched, fetch.version != "0" else { throw PhraseError.notSaved }
            let obj = try HomeVault.openRawObject(fetch.bytes, dek: dek)
            let map = try HomeCrypto.unpack(fetch.bytes).keys
            let next = Phrase.withPhraseWrap(obj: obj, keys: map, wrap: wrap, added: nowMS, tag: tag)
            let sealed = try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek)
            do {
                return try await client.phraseRegister(keys, token: session.token, proof: proof,
                                                       blob: sealed, ifMatch: fetch.version)
            } catch PhraseError.vaultChanged {
                continue
            }
        }
        throw PhraseError.vaultChanged
    }

    /// The password-manager tag the save step files the phrase under: the
    /// vault's own when it has one (made once, never changed), else a fresh
    /// one that the save will write. "" when the vault can't be read — the
    /// save step then shows the plain "Eleven account".
    public static func phraseAccountTag(session: HomeSession? = HomeSessionStore.load(),
                                        client: HomeClient = HomeClient()) async -> String {
        guard let session, let dek = session.dek,
              let fetch = try? await client.fetchBlob(token: session.token),
              let obj = try? HomeVault.openRawObject(fetch.bytes, dek: dek) else { return "" }
        let have = Phrase.accountTag(of: obj)
        return have.isEmpty ? Phrase.newAccountTag() : have
    }

    /// Remove the phrase. ALWAYS shuts the door at home first — POST
    /// /api/phrase/remove carries the wrap-less re-sealed vault, so the
    /// phrase stops signing in and stops unlocking in one step. A save race
    /// (409 version conflict) re-reads and re-applies; 409 "last way" is
    /// home's last-method guard (.lastMethod) and an empty keys map the
    /// vault's own (.lastWayIn); 404 means home has no phrase already — then any
    /// wrap still in the vault is dropped with a plain blob write.
    public static func removePhrase(proof: String, session: HomeSession? = HomeSessionStore.load(),
                                    client: HomeClient = HomeClient()) async throws {
        guard let session, let dek = session.dek else { throw PhraseError.failed(0, "") }
        for _ in 0..<3 {
            let fetched: HomeClient.BlobFetch?
            do { fetched = try await client.fetchBlob(token: session.token) } catch { throw PhraseError.failed(0, "") }
            guard let fetch = fetched else { throw PhraseError.failed(0, "") }
            let obj = try HomeVault.openRawObject(fetch.bytes, dek: dek)
            let map = try HomeCrypto.unpack(fetch.bytes).keys
            let next = Phrase.withoutPhrase(obj: obj, keys: map)
            guard !next.keys.isEmpty else { throw PhraseError.lastWayIn }
            let sealed = try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek)
            do {
                _ = try await client.phraseRemove(token: session.token, proof: proof, blob: sealed,
                                                  ifMatch: fetch.version)
                return
            } catch PhraseError.vaultChanged {
                continue
            } catch PhraseError.noPhrase {
                // Already gone at home. Leave no stale wrap behind.
                guard Phrase.hasEntry(map) else { return }
                if (try? await client.putBlob(token: session.token, bytes: sealed, ifMatch: fetch.version)) != nil {
                    return
                }
                continue // nil = a 409 race (or transport) — re-read and try again
            }
        }
        throw PhraseError.vaultChanged
    }
}

// ---- the entry field's local brake ----------------------------------------------

/// 🤖 The phrase field's own miss counter (phrasecard.js mountPhraseEntry):
/// after 5 misses — or a 429 from home — the field says "Too many tries" and
/// waits a minute. Local and per-field; home's brake is the real one.
public struct PhraseEntryGate: Equatable {
    public static let missLimit = 5
    public static let wait: TimeInterval = 60

    public private(set) var misses = 0
    public private(set) var lockedUntil: Date?

    public init() {}

    public func locked(now: Date = Date()) -> Bool { lockedUntil.map { now < $0 } ?? false }

    /// Record a failed try; returns the line to show.
    public mutating func failed(_ error: PhraseError, now: Date = Date()) -> String {
        switch error {
        case .rateLimited:
            lockedUntil = now.addingTimeInterval(Self.wait)
            return PhraseCopy.t("signin.rateLimited")
        case .notMatched:
            misses += 1
            if misses >= Self.missLimit {
                lockedUntil = now.addingTimeInterval(Self.wait)
                misses = 0
            }
            return locked(now: now) ? PhraseCopy.t("signin.rateLimited") : PhraseCopy.t("signin.notMatched")
        default:
            return Self.fallbackLine
        }
    }

    /// phrasecard.js friendlyMessage's fallback — the entry field's line for
    /// every failure that isn't a miss or a brake.
    public static let fallbackLine = "Something went wrong — try again."

    public mutating func succeeded() { misses = 0 }
}
