import CryptoKit
import Foundation

// 🤖 "I don't have another device" and Start fresh, natively: the twin of the
// web's lockedout.js + homelockedout.js (the server half is
// home/startfresh.go; docs/accounts-and-recovery.md § Start fresh). The
// screens are LockedOutView.
//
// Start fresh gives a signed-in account whose list nothing can open a new list
// under a new phrase. Home holds the old locked list for 30 days. A device
// that still has a key to the old one keeps its spaces, says why it needs
// unlocking, and puts them on the new list once it is (HomeSync.push). A saved
// key that still opens the old one brings its spaces back too (HeldList.swift).
public enum LockedOut {
    /// What someone without another device can still use.
    public struct Ways: Equatable, Sendable {
        public var phrase = false
        public var passkey = false
        /// 🤖 Some device still holds a key to the list.
        public var device = false
        public var fresh = false
        /// A phrase is the only thing that opens the list, so someone who has
        /// lost theirs can say so and start fresh too.
        public var lost = false
        /// 🤖 Every passkey with a key to the list was used here and didn't open
        /// it. They may work somewhere this person can't get to, so they don't
        /// stand in the way of starting fresh, which says to try there first.
        public var tried = false
        public init(phrase: Bool = false, passkey: Bool = false, device: Bool = false, fresh: Bool = false,
                    lost: Bool = false, tried: Bool = false) {
            self.phrase = phrase
            self.passkey = passkey
            self.device = device
            self.fresh = fresh
            self.lost = lost
            self.tried = tried
        }
    }

    /// `keys` is the locked list's keys map and `anchors` the account's
    /// sign-in methods; nil means we couldn't read it. Start fresh is offered
    /// only when we KNOW nothing they still have opens the list, never because
    /// a read failed (lockedout.js waysBack).
    static func waysBack(keys: [String: String]?, anchors: [HomeClient.AnchorEntry]?, tried: Set<String> = []) -> Ways {
        guard let keys, let anchors, let live = HomeSync.livePasskeys(anchors) else { return Ways() }
        // A phrase needs both halves: home signs it in, the wrap opens the list.
        let phrase = HomeSync.serverHasPhrase(anchors) && Phrase.hasEntry(keys)
        let rest = keys.filter { $0.key != Phrase.entry }
        let passkeys = rest.keys.filter { HomeDeviceKey.kind(of: $0) == .passkey && live.contains($0) }
        let allTried = !passkeys.isEmpty && tried.isSuperset(of: passkeys)
        let nothingElse = !HomeDeviceKey.hasWayInBeyondDevices(rest, livePasskeys: allTried ? [] : live)
        return Ways(phrase: phrase,
                    passkey: !passkeys.isEmpty,
                    device: rest.keys.contains { HomeDeviceKey.kind(of: $0) == .device },
                    fresh: !phrase && nothingElse, lost: phrase && nothingElse,
                    tried: allTried)
    }

    /// The ways left and the support code ("" = home didn't say). Ways that
    /// came back empty mean the read failed, or a key this app is too old to
    /// know: never "there is no way in".
    public struct Look: Equatable, Sendable {
        public var ways: Ways
        public var code: String
        /// 🤖 What a passkey used here showed about the list (nil: none was).
        public var tried: Tried?
        public init(ways: Ways = Ways(), code: String = "", tried: Tried? = nil) {
            self.ways = ways
            self.code = code
            self.tried = tried
        }
    }

    public static func look(token: String, client: HomeClient = HomeClient()) async -> Look {
        async let listing = try? client.account(token: token)
        let keys = (try? await client.fetchBlob(token: token)).flatMap { try? HomeCrypto.unpack($0.bytes).keys }
        let account = await listing
        return Look(ways: waysBack(keys: keys, anchors: account?.anchors, tried: triedKeys), code: account?.code ?? "",
                    tried: passkeyTried(keys: keys, anchors: account?.anchors))
    }

    // ---- what this device remembers about it -----------------------------------

    private static func key(_ name: String) -> String { "lchat.home.\(name)" + HomeBase.storageSuffix }

    /// They started fresh on this device: an empty list says "rejoin your
    /// spaces" instead of looking like a first run.
    public static var startedFresh: Bool { UserDefaults.standard.bool(forKey: key("startedFresh")) }
    /// The saved list got a new key somewhere else, so this device is locked.
    public static var newKeyElsewhere: Bool { UserDefaults.standard.bool(forKey: key("newKeyElsewhere")) }

    static func noteStartedFresh() {
        UserDefaults.standard.set(true, forKey: key("startedFresh"))
        UserDefaults.standard.removeObject(forKey: key("newKeyElsewhere"))
    }
    static func noteNewKeyElsewhere() { UserDefaults.standard.set(true, forKey: key("newKeyElsewhere")) }
    /// A session was stored or dropped: an unlock ends "locked", and a
    /// sign-out ends both.
    static func sessionStored(_ session: HomeSession?) {
        if session == nil {
            UserDefaults.standard.removeObject(forKey: key("startedFresh"))
            HeldList.forget()
        }
        if session?.dek != nil || session == nil {
            UserDefaults.standard.removeObject(forKey: key("newKeyElsewhere"))
        }
    }

    // ---- "This device can't approve your other devices yet" --------------------

    /// Holds spaces, but no Eleven account to approve a new device with.
    public static func approverCardDue(hasSpaces: Bool, signedIn: Bool, snoozed: Bool) -> Bool {
        hasSpaces && !signedIn && !snoozed
    }
    public static let approverSnoozeKey = "lchat.home.approverCardSnoozed"
}

/// Start fresh didn't happen; the line to show. Nothing has changed.
public enum StartFreshError: LocalizedError, Equatable {
    case taken, failed
    public var errorDescription: String? {
        LockoutCopy.t(self == .taken ? "fresh.taken" : "fresh.failed")
    }
}

extension HomeClient {
    /// GET /api/anchors, whole: the sign-in methods plus the support code
    /// (home/support.go), which identifies the account and opens nothing.
    public func account(token: String) async throws -> (anchors: [AnchorEntry], code: String) {
        var req = URLRequest(url: base.appending(path: "/api/anchors"))
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        struct R: Decodable { let anchors: [AnchorEntry]?; let account: String? }
        let r = try JSONDecoder().decode(R.self, from: data)
        return (r.anchors ?? [], r.account ?? "")
    }
}

extension HomeSync {
    /// The new list Start fresh saves, sealed under `dek`: this device's own
    /// spaces (any joined while it was locked), the phrase, and this device's
    /// wrap. `fresh` rides inside the encrypted list, so any of the person's
    /// devices knows; home only knows that it happened.
    static func freshVault(instances: [SavedInstance], dek: SymmetricKey, phrase: Phrase.Keys, tag: String,
                           device: HomeDeviceKey?, now: Double) throws -> Data {
        let base = patchedVault(["v": 1, "servers": [[String: Any]](), "fresh": ["at": now]], instances: instances)
        var next = Phrase.withPhraseWrap(obj: base, keys: [:], wrap: try Phrase.wrap(dek, kek: phrase.kek),
                                         added: now, tag: tag)
        if let device {
            next = HomeDeviceKey.withDeviceWrap(obj: next.obj, keys: next.keys, id: device.id, label: device.label,
                                                pub: device.pub, added: now, wrap: try device.wrap(dek))
        }
        return try HomeVault.sealRawObject(next.obj, keys: next.keys, dek: dek)
    }

    /// Swap the locked list for a new one under `keys`, in one step at home
    /// (which holds the old one for 30 days). Returns the new key. Nothing on
    /// this device changes until home has taken it. A list saved meanwhile is
    /// re-read, so it's always the newest one that is held.
    static func replaceWithFresh(_ keys: Phrase.Keys, tag: String, proof: String, token: String,
                                 instances: [SavedInstance], device: HomeDeviceKey?,
                                 client: HomeClient = HomeClient()) async throws -> SymmetricKey {
        let dek = HomeCrypto.generateDEK()
        let now = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        let sealed = try freshVault(instances: instances, dek: dek, phrase: keys, tag: tag, device: device, now: now)
        for _ in 0..<3 {
            // No list at all isn't a lockout, and an empty one must never be
            // an account's first (home/startfresh.go refuses it too).
            guard let fetch = try? await client.fetchBlob(token: token) else { throw StartFreshError.failed }
            do {
                _ = try await client.phraseRegister(keys, token: token, proof: proof, blob: sealed,
                                                    ifMatch: fetch.version, fresh: true)
                return dek
            } catch PhraseError.vaultChanged {
                continue
            } catch let e as PhraseError where e == .confirm || e == .wrongAccount {
                throw e // the caller asks them to confirm again
            } catch PhraseError.phraseTaken {
                throw StartFreshError.taken
            } catch {
                throw StartFreshError.failed
            }
        }
        throw StartFreshError.failed
    }

    /// Start fresh on this device, which comes out unlocked.
    public static func startFresh(_ keys: Phrase.Keys, tag: String, proof: String,
                                  instances: [SavedInstance]) async throws {
        guard let session = HomeSessionStore.load(), session.dek == nil else { throw StartFreshError.failed }
        let dek = try await replaceWithFresh(keys, tag: tag, proof: proof, token: session.token,
                                             instances: instances, device: HomeDeviceKey.ensure())
        HomeDeviceKey.trust(dek)
        LockedOut.noteStartedFresh()
        let unlocked = HomeSession(token: session.token, credentialID: "", dek: dek)
        HomeSessionStore.save(unlocked)
        pushSoon(instances: instances) // clears any "unlock to save" line
        // Binds this sign-in to this device, so removing it elsewhere works.
        Task { await ensureDeviceWrap(session: unlocked, explicit: true) }
    }

    /// The saved list no longer opens with this session's key. A fresh key
    /// lost the race for the account's first list; otherwise the list was
    /// started again on another device. This device's own wrap may open it;
    /// if not, it's locked here: the sign-in stays, and so do its spaces.
    /// Returns the session to carry on with, nil when locked. Bytes that
    /// aren't a list at all change nothing.
    static func rekeyed(_ session: HomeSession, envelope: Data) -> HomeSession? {
        guard let cur = HomeSessionStore.load(), cur.dekB64 == session.dekB64 else { return nil }
        switch newKey(envelope, device: HomeDeviceKey.load()) {
        case .unreadable:
            return nil
        case .opens(let dek):
            let next = HomeSession(token: cur.token, credentialID: "", dek: dek)
            HomeSessionStore.save(next)
            return next
        case .locked:
            if session.fresh != true { LockedOut.noteNewKeyElsewhere() }
            demote(session)
            return nil
        }
    }

    enum NewKey { case opens(SymmetricKey), locked, unreadable }

    /// What a list this session's key doesn't open means for this device.
    static func newKey(_ envelope: Data, device: HomeDeviceKey?) -> NewKey {
        guard let keys = try? HomeCrypto.unpack(envelope).keys, !keys.isEmpty else { return .unreadable }
        guard let device, let opened = unlockWithDevice(envelope, device: device) else { return .locked }
        return .opens(opened.dek)
    }
}
