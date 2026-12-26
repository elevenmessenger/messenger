// IntegrityMonitor.swift — the stateful half of native tamper-evidence, the
// twin of integrity.js's createIntegrity. Polls GET /api/checkpoints, verifies
// each new checkpoint, remembers the verified head, and compares gossiped peer
// heads to detect forks/rollback/withholding. @MainActor + single-process, so
// (unlike the web's multi-tab localStorage) the monitor never races ITSELF —
// the feed and the poll timer are the same actor. It does NOT follow that its
// UserDefaults persistence is race-free: UserDefaults.standard is a
// process-global store shared with other writers (e.g. ThreadStore's read
// watermark), so every writer of it must stay on the main actor or a
// background write will corrupt CFPrefs mid-encode. Two rules keep that true
// here: this class is @MainActor (so save() runs on main), and folding a whole
// page of history coalesces into ONE save via withCoalescedSave (below) rather
// than a per-message burst of main-thread writes.
//
// Detection only in this slice: alerts are recorded and published; how they
// surface (the failure banner, /integrity) is the UI layer. `onAlert` fires
// once per genuinely-new alert so a persistent condition doesn't re-nag.

import CryptoKit
import Foundation

/// Where the monitor persists its state. UserDefaults-backed in the app, an
/// in-memory fake in tests. The verified head is not secret — it's a
/// commitment the server already published — so plain per-instance storage is
/// fine (no Keychain needed).
public protocol IntegrityStore: AnyObject {
    func loadIntegrity() -> Data?
    func saveIntegrity(_ data: Data)
}

/// UserDefaults-backed store, one key per instance host.
public final class UserDefaultsIntegrityStore: IntegrityStore {
    private let defaults: UserDefaults
    private let key: String
    public init(host: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "lchat_ckpt_" + host
    }
    public func loadIntegrity() -> Data? { defaults.data(forKey: key) }
    public func saveIntegrity(_ data: Data) { defaults.set(data, forKey: key) }
}

/// Persisted monitor state (mirrors integrity.js's lchat_ckpt blob).
struct IntegrityState: Codable {
    var head: CkptHead?
    var hist: [CkptGossip] = []
    var roots: [String] = []          // verified checkpoint roots (inclusion-proof trust)
    var alerts: [CkptAlert] = []
    var acked: [String] = []
    var pending: PendingAhead?
    var sigOk: Bool?
    var pub: String?
    var lastPollAt: Int64?
    var gossipSeen: Int = 0
    var gossipMatch: Int = 0
    var sampleVerified: Int = 0       // held messages proven committed via inclusion proofs

    struct PendingAhead: Codable { var seqTo: Int64; var chain: String; var at: Int64 }
}

@MainActor
public final class IntegrityMonitor: ObservableObject {
    /// How long a gossiped head may stay ahead of everything the server shows
    /// us before we call it withholding (the sweep runs every 5 minutes).
    public static let aheadGraceMs: Int64 = 15 * 60 * 1000
    private static let histKeep = 64
    private static let rootsKeep = 64
    private static let alertsKeep = 20
    private static let pageSize = 100

    private let store: IntegrityStore
    private let now: () -> Int64
    /// Fires once per genuinely-new alert (raises the failure banner).
    public var onAlert: ((CkptAlert) -> Void)?

    /// Published so SwiftUI (the banner) reacts to failures without polling.
    @Published public private(set) var unresolved: [CkptAlert] = []

    private var state: IntegrityState

    // Coalesced-save scope (see withCoalescedSave): while deferring, save()
    // just flags the state dirty and returns; the flush happens once when the
    // outermost scope exits.
    private var saveDeferred = false
    private var saveDirty = false

    public init(store: IntegrityStore, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.store = store
        self.now = now
        if let data = store.loadIntegrity(), let s = try? JSONDecoder().decode(IntegrityState.self, from: data) {
            state = s
        } else {
            state = IntegrityState()
        }
        recomputeUnresolved()
    }

    // MARK: emit / receive gossip

    /// The `_ckpt` value for an outgoing payload (nil before the first verified
    /// head). Injected inside the encrypted message so the server can't strip it.
    public func gossipOut() -> CkptGossip? { state.head?.gossip }

    /// Fold a peer's `_ckpt` from a decrypted incoming payload — live AND
    /// history (the server chooses which path a message arrives by, so both
    /// must count). `countPeer` guards the stat: own echoes and history
    /// refolds compare (evidence is evidence) but don't inflate the peer count.
    @discardableResult
    public func gossipIn(_ gossip: CkptGossip, countPeer: Bool = true) -> String {
        let v = Checkpoint.gossipVerdict(head: state.head, hist: state.hist, gossip: gossip)
        if countPeer && (v == "match" || v == "fork" || v == "ahead") {
            state.gossipSeen += 1
            if v == "match" { state.gossipMatch += 1 }
        }
        if v == "fork" { addAlert(CkptAlert(kind: "gossip-fork", seqTo: gossip.seqTo, id: nil, at: now())) }
        if v == "ahead" {
            if state.pending == nil || gossip.seqTo > state.pending!.seqTo {
                let at = state.pending?.at ?? now()
                state.pending = .init(seqTo: gossip.seqTo, chain: gossip.chain, at: at)
            }
        }
        save()
        return v
    }

    /// Run `body` with the per-call UserDefaults writes coalesced into a single
    /// save at the end. Folding a page of history calls gossipIn once per
    /// decrypted message; without this each call would re-encode and rewrite the
    /// whole state blob to UserDefaults on the main thread — a burst that both
    /// wastes work and widens the window for a cross-thread CFPrefs race. Alert
    /// publishing (recomputeUnresolved / onAlert) still fires per call, so the
    /// banner reacts immediately; only the disk write is deferred. Re-entrant.
    public func withCoalescedSave(_ body: () -> Void) {
        let wasDeferred = saveDeferred
        saveDeferred = true
        body()
        saveDeferred = wasDeferred
        if !saveDeferred && saveDirty {
            saveDirty = false
            save()
        }
    }

    /// recordAlert lets other subsystems (e.g. key-transparency bind-MAC
    /// verification) file an integrity alert through the same deduped,
    /// banner-raising path the chain checks use. `key` distinguishes instances
    /// of the same kind (e.g. a user id) so re-checking the same member doesn't
    /// spam. Mirrors integrity.js recordAlert.
    public func recordAlert(kind: String, key: Int64) {
        addAlert(CkptAlert(kind: kind, seqTo: nil, id: key, at: now()))
        save()
    }

    /// 🤖 How somebody's published key did against their invite (ThreadStore's
    /// verifyInviteBindings). The warning is for that person AND that key, so
    /// dismissing it doesn't cover another key put in its place later.
    ///
    /// Warnings used to be for the person alone. One from then, dismissed or
    /// not, is taken to be about the key published now, whether or not the key
    /// passes: otherwise the dismissal would cover whichever key failed next.
    /// Mirrors integrity.js keyChecked.
    public func keyChecked(uid: String, publicKey: String, ok: Bool) {
        let kind = "key-substitution"
        let id = Self.keyID(uid, publicKey), person = Self.personID(uid)
        let before = "\(kind):\(person)", after = "\(kind):\(id)"
        if state.acked.contains(before) || state.alerts.contains(where: { $0.key == before }) {
            state.acked = Self.lastOfEach(state.acked.map { $0 == before ? after : $0 })
            let had = state.alerts.contains { $0.key == after }
            state.alerts = state.alerts.compactMap { a in
                guard a.key == before else { return a }
                var a = a
                a.id = id
                return had ? nil : a
            }
            save()
        }
        if !ok { recordAlert(kind: kind, key: id) }
    }

    /// Checks an invited person's published key against the links they were sent.
    func inviteeChecked(uid: String, publicKey: String, bindKeys: String, mac: String?) {
        guard !publicKey.isEmpty else { return } // not keyed yet
        // No MAC (pre-KT) can't be checked, which isn't a failure. It's still the
        // key an older dismissal is about.
        let ok = (mac ?? "").isEmpty || InviteCrypto.verifyBindMac(anyOf: bindKeys, pubB64: publicKey, macB64: mac ?? "")
        keyChecked(uid: uid, publicKey: publicKey, ok: ok)
    }

    /// An alert's id is a number: the start of a hash of the person and the key.
    static func keyID(_ uid: String, _ publicKey: String) -> Int64 {
        SHA256.hash(data: Data("\(uid) \(publicKey)".utf8)).prefix(8)
            .reduce(Int64(0)) { $0 << 8 | Int64($1) }
    }

    /// The id from when a warning was for the person alone.
    static func personID(_ uid: String) -> Int64 {
        var h: UInt64 = 1469598103934665603
        for b in uid.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return Int64(bitPattern: h)
    }

    // MARK: inclusion-proof sampling

    /// sampleAndVerify proves a handful of messages the client HOLDS are
    /// committed to the chain (docs/tamper-evidence.md client sampling). For
    /// each (msgID, blobHash) sample, fetch its inclusion proofs and check them
    /// against roots we verified via the signed chain. Sound + false-alarm-free:
    ///   • a proof against a trusted root whose audit path doesn't recompute →
    ///     the server forged it → "bad-proof" alert.
    ///   • a proof against a trusted root matching our held ciphertext → that
    ///     message is provably committed (counted).
    ///   • no matching proof → NOT alarmed (could be too recent to checkpoint).
    /// Mirror of integrity.js sampleAndVerify.
    @discardableResult
    public func sampleAndVerify(_ samples: [(msgID: Int64, blobHash: String)],
                                fetchProof: (Int64) async -> CheckpointProofResponse?) async -> (checked: Int, verified: Int) {
        let trusted = Set(state.roots)
        guard !trusted.isEmpty else { return (0, 0) } // nothing verified to check against yet
        var checked = 0, verified = 0
        for s in samples {
            guard let resp = await fetchProof(s.msgID), let proofs = resp.proofs else { continue }
            checked += 1
            for proof in proofs {
                guard trusted.contains(proof.root) else { continue } // a checkpoint we haven't verified
                let (ok, _) = Checkpoint.verifyInclusion(proof)
                if !ok {
                    addAlert(CkptAlert(kind: "bad-proof", seqTo: proof.seq, id: nil, at: now()))
                    continue
                }
                if proof.blob_hash == s.blobHash { verified += 1 }
            }
        }
        state.sampleVerified += verified
        save()
        return (checked, verified)
    }

    // MARK: poll

    /// Verify everything past our head. The first page re-fetches the head row
    /// itself (after = head.id - 1) so a served chain that lost our verified
    /// head — a rollback — is caught, not mistaken for silence. Network
    /// failures are silent (next poll retries); verification failures alert and
    /// stop; malformed rows alert, never throw. `fetchPage` returns the parsed
    /// /api/checkpoints body (nil on a network error).
    public func poll(_ fetchPage: (Int64) async -> CheckpointsResponse?) async {
        if state.sigOk == nil { state.sigOk = true } // CryptoKit always has Ed25519
        var first = true
        var caughtUp = false
        var pages = 0
        while pages < 50 {
            pages += 1
            let after: Int64 = state.head.map { $0.id - (first ? 1 : 0) } ?? 0
            guard let resp = await fetchPage(after), let rowsAll = resp.checkpoints else {
                save(); return // offline / bad response — nothing to conclude
            }
            let rawLen = rowsAll.count
            var rows = rowsAll
            if let head = state.head, first {
                guard let mine = rows.first(where: { $0.id == head.id }),
                      mine.seq_to == head.seqTo, mine.chain == head.chain else {
                    addAlert(CkptAlert(kind: "rollback", seqTo: head.seqTo, id: head.id, at: now()))
                    save(); return
                }
                rows = rows.filter { $0.id > head.id }
            }
            first = false
            if let pk = resp.public_key, !pk.isEmpty {
                if let have = state.pub, have != pk {
                    addAlert(CkptAlert(kind: "key-change", seqTo: nil, id: 0, at: now()))
                    save(); return
                }
                if state.pub == nil { state.pub = pk }
            }
            if !rows.isEmpty {
                let out = Checkpoint.verifyPage(rows, prior: state.head, checkSigs: state.sigOk ?? true)
                for a in out.alerts { addAlert(a) }
                if let h = out.head { state.head = h }
                state.hist = Array((state.hist + out.hist).suffix(Self.histKeep))
                state.roots = Array((state.roots + out.roots).suffix(Self.rootsKeep))
                if out.fatal { save(); return }
            }
            if rawLen < Self.pageSize { caughtUp = true; break }
        }
        // Resolve a pending "ahead" gossip: once our verified head reaches its
        // seq, matching boundary → clean, mismatched/missing → fork. Past the
        // grace window unresolved (and caught up) → the server is withholding.
        if let p = state.pending, let head = state.head, head.seqTo >= p.seqTo {
            if Checkpoint.gossipVerdict(head: head, hist: state.hist, gossip: CkptGossip(seqTo: p.seqTo, chain: p.chain)) == "fork" {
                addAlert(CkptAlert(kind: "gossip-fork", seqTo: p.seqTo, id: nil, at: now()))
            }
            state.pending = nil
        } else if let p = state.pending, caughtUp, now() - p.at > Self.aheadGraceMs {
            addAlert(CkptAlert(kind: "withheld", seqTo: p.seqTo, id: nil, at: now()))
            state.pending = nil
        }
        state.lastPollAt = now()
        save()
    }

    // MARK: banner / report accessors

    /// Alerts the member hasn't dismissed — what the failure banner shows.
    public func unresolvedAlerts() -> [CkptAlert] {
        state.alerts.filter { a in !state.acked.contains(a.key) }
    }

    /// Dismiss every current alert from the banner. A later, DIFFERENT alert
    /// (new kind or seq) re-raises; the record itself is kept for /integrity.
    /// 🤖 The newest dismissals are kept, and what's dismissed now goes last, so
    /// it can't be what's dropped.
    public func acknowledge() {
        state.acked = Self.lastOfEach(state.acked + state.alerts.map { $0.key }).suffix(Self.alertsKeep * 2)
        save()
    }

    /// Read-only snapshot for the /integrity report.
    public struct Report: Sendable {
        public var head: CkptHead?
        public var lastPollAt: Int64?
        public var sigOk: Bool
        public var gossipSeen: Int
        public var gossipMatch: Int
        public var sampleVerified: Int
        public var alertCount: Int
        public var latestAlertKind: String?
    }
    public func report() -> Report {
        Report(head: state.head, lastPollAt: state.lastPollAt, sigOk: state.sigOk ?? true,
               gossipSeen: state.gossipSeen, gossipMatch: state.gossipMatch,
               sampleVerified: state.sampleVerified,
               alertCount: state.alerts.count, latestAlertKind: state.alerts.last?.kind)
    }

    // MARK: shared copy (identical on iOS + Mac)

    /// Plain-language line for an alert kind — members, not developers. Every
    /// kind is a server misbehaviour the E2E rule is meant to make un-hideable.
    /// Mirrors the web's integrityAlertMessage.
    nonisolated public static func alertMessage(_ kind: String) -> String {
        switch kind {
        case "gossip-fork":
            return "Your record of this space's history disagrees with another member's. A trustworthy server shows everyone the same history — this one may not have."
        case "rollback":
            return "This space's server served an older version of its history than your device had already verified."
        case "withheld":
            return "Another member has verified activity in this space that this space's server won't show you."
        case "bad-signature", "malformed":
            return "This space's activity record failed its cryptographic check — it may have been altered."
        case "broken-link", "bad-chain-hash", "gap", "row-drift", "key-change":
            return "This space's activity record doesn't hold together as it should — a sign it may have been altered."
        case "bad-proof":
            return "The server couldn't prove one of your messages is in this space's activity record — a sign the record may have been altered."
        case "key-substitution":
            return "The key shown for someone you invited isn't the one they set up with. The server may have swapped in its own key to read your messages — don't share anything sensitive, and check with them on another channel."
        default:
            return "This space failed an integrity check."
        }
    }

    /// The /integrity read-out, one string per line. Pluralised + localised
    /// counts (AGENTS.md), matching the web command's private reply.
    public func reportLines() -> [String] {
        let r = report()
        var lines: [String] = []
        if let head = r.head {
            lines.append("Verified up to entry \(head.seqTo.formatted()), chain \(head.chain.prefix(12))…")
            if let ms = r.lastPollAt {
                let when = Date(timeIntervalSince1970: Double(ms) / 1000)
                    .formatted(date: .abbreviated, time: .shortened)
                lines.append("Last checked: \(when)")
            }
            lines.append(r.sigOk
                ? "Signatures: verified (Ed25519)"
                : "Signatures: not checked on this device; the hash chain is still verified")
            if r.gossipSeen > 0 {
                let heads = r.gossipSeen == 1 ? "1 peer's record" : "\(r.gossipSeen.formatted()) peers' records"
                lines.append("Cross-checked against \(heads) (\(r.gossipMatch.formatted()) matched)")
            }
            if r.sampleVerified > 0 {
                lines.append("Your messages proven in the record: \(r.sampleVerified.formatted())")
            }
        } else {
            lines.append("No verified checkpoints yet — the chain starts with this space's first activity.")
        }
        let unresolved = unresolvedAlerts()
        if unresolved.isEmpty {
            lines.append("No integrity alerts.")
        } else {
            let n = unresolved.count
            let noun = n == 1 ? "1 integrity alert" : "\(n.formatted()) integrity alerts"
            lines.append("⚠️ \(noun) — latest: \(unresolved.last!.kind). Keep this device — its records are the evidence — and contact your space's admin.")
        }
        return lines
    }

    // MARK: internals

    /// Each key once, where it last appears, in order.
    private static func lastOfEach(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return Array(keys.reversed().filter { seen.insert($0).inserted }.reversed())
    }

    private func addAlert(_ a: CkptAlert) {
        guard !state.alerts.contains(where: { $0.kind == a.kind && $0.seqTo == a.seqTo && $0.id == a.id }) else { return }
        state.alerts = Array(state.alerts.suffix(Self.alertsKeep - 1)) + [a]
        onAlert?(a)
    }

    private func save() {
        recomputeUnresolved()
        // Inside a withCoalescedSave scope, defer the actual disk write to the
        // single flush at scope exit (see withCoalescedSave).
        if saveDeferred { saveDirty = true; return }
        if let data = try? JSONEncoder().encode(state) { store.saveIntegrity(data) }
    }

    private func recomputeUnresolved() {
        unresolved = state.alerts.filter { a in !state.acked.contains(a.key) }
    }
}
