import Combine
import CryptoKit
import Foundation

// 🤖 Unlock from another device — the two drivers, shared by iOS
// and the Mac (the views are HomeApprovalViews; the pure state machines and
// relay calls are HomeApprovalFlow; the crypto is HomeApproval). They run
// the exact exchange the web runs (home/web/static/home.js § approve from a
// device you already use), against the same relay, so any mix works:
// app approves app, app approves browser, browser approves app.
//
// Polling, plus 🤖 approval pushes (HomePush; home/approvalpush.go) that
// only make the inbox look sooner — the new device asks every 2 s
// while its request is open; an unlocked app checks its inbox every 15 s
// while it's in the foreground. The one-shot exchange keys are software P-256
// keys that live only in these objects and are dropped with the exchange.

// ---- the new device -------------------------------------------------------------

@MainActor
public final class ApprovalRequester: ObservableObject {
    @Published public private(set) var state = NewDeviceApproval()
    /// The relay said "too many requests" — say wait, not "went wrong".
    @Published public private(set) var busyNote = false
    @Published public private(set) var starting = false
    /// 🤖 The person said the codes didn't match: the request was withdrawn,
    /// and the line says nothing was shared.
    @Published public private(set) var stopped = false

    private let client: HomeClient
    /// Hands the verified DEK to the host, which opens + adopts the vault.
    /// Throwing lands the exchange in `failed` (nothing was adopted).
    private let adopt: (SymmetricKey) async throws -> Void
    private var keys: P256.KeyAgreement.PrivateKey?
    private var nonce = Data()
    private var poller: Task<Void, Never>?
    private var claiming = false

    public init(client: HomeClient = HomeClient(),
                adopt: @escaping (SymmetricKey) async throws -> Void) {
        self.client = client
        self.adopt = adopt
    }

    /// Whether the start button reads "Ask again" (a finished attempt).
    public var hasAttempted: Bool { ![.idle, .cancelled].contains(state.phase) }

    /// Open a request (commit only — the key and nonce stay hidden until an
    /// approver has committed its own).
    public func start() async {
        // Re-entry guard: a fast double tap can call this twice before the
        // button repaints disabled, and two overlapping opens would pin one
        // request's id to the other's keys (a reveal the relay refuses, plus
        // an orphaned request eating a slot). One open at a time, and never
        // over a live one.
        guard !starting, !state.isLive else { return }
        starting = true
        defer { starting = false }
        stopPolling()
        state = NewDeviceApproval()
        busyNote = false
        stopped = false
        guard let token = HomeSessionStore.load()?.token else { set(.failed); return }
        let priv = P256.KeyAgreement.PrivateKey()
        let nonce = Self.random32()
        let commit = HomeApproval.commit(pubN: priv.publicKey.x963Representation, nonceN: nonce)
        let r = await client.approval("POST", "", token: token,
                                      body: ["commit": commit.base64urlEncodedString()])
        busyNote = r.status == 429
        guard r.ok, let id = r.string("id") else { set(.failed); return }
        keys = priv
        self.nonce = nonce
        set(.opened(id: id))
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, await self.tick(token: token) else { return }
            }
        }
    }

    /// The person tapped "They match". Claims at once if the approver
    /// already approved; otherwise the next poll that sees the approval does.
    public func confirmCodesMatch() { set(.confirmed) }

    /// Withdraw the request (gone at once on the relay).
    public func cancel() {
        guard state.phase != .claiming else { return }
        if state.isLive, let token = HomeSessionStore.load()?.token {
            let path = HomeClient.approvalPath(state.id)
            Task { [client] in _ = await client.approval("DELETE", path, token: token) }
        }
        set(.cancelled)
    }

    /// 🤖 The person tapped "They don't match": withdraw the request (the
    /// other screen's Allow goes with it) and say nothing was shared.
    public func codesDontMatch() {
        guard state.phase == .comparing else { return }
        cancel()
        stopped = true
    }

    /// Back to the start button (a finished attempt's "Back").
    public func reset() {
        stopPolling()
        keys = nil
        stopped = false
        state = NewDeviceApproval()
    }

    // One poll; false once there's nothing more to watch.
    private func tick(token: String) async -> Bool {
        guard state.isLive, state.phase != .claiming else { return false }
        let id = state.id
        let r = await client.approval("GET", HomeClient.approvalPath(id), token: token)
        // Cancelled, or both taps landed and the claim took over, meanwhile.
        guard state.isLive, state.phase != .claiming, state.id == id else { return false }
        if r.status == 404 { set(.expired); return false }
        guard r.ok else { return true } // an offline blip — next tick
        if r.string("state") == "declined" { set(.declined); return false }
        if state.phase == .waiting, let pubA = r.string("pub_a"), let nonceA = r.string("nonce_a"), let keys {
            guard let pubAData = Data(base64urlEncoded: pubA), pubAData.count == 65,
                  let nonceAData = Data(base64urlEncoded: nonceA), nonceAData.count == 32 else {
                set(.failed)
                return false
            }
            // An approver joined: open our commitment, with our name sealed
            // to ITS key (the relay never reads it), and show the code.
            let name = HomeDeviceKey.load()?.label ?? HomeDeviceKey.label(deviceNoun: HomeDeviceKey.deviceNoun)
            guard let sealed = try? HomeApproval.sealLabel(name, pubAB64: pubA) else { set(.failed); return false }
            let pubN = keys.publicKey.x963Representation
            let rr = await client.approval("POST", HomeClient.approvalPath(id, "reveal"), token: token, body: [
                "pub": pubN.base64urlEncodedString(), "nonce": nonce.base64urlEncodedString(), "label": sealed,
            ])
            guard state.phase == .waiting, state.id == id else { return false }
            if !rr.ok { set(rr.status == 404 ? .expired : .failed); return false }
            let code = HomeApproval.code(pubN: pubN, nonceN: nonce, pubA: pubAData, nonceA: nonceAData)
            set(.contributed(pubA: pubA, nonceA: nonceA, code: code))
        }
        if r.string("state") == "approved" { set(.approved) }
        return state.isLive && state.phase != .claiming
    }

    private func set(_ ev: NewDeviceApproval.Event) {
        state = state.step(ev)
        if !state.isLive {
            stopPolling()
            keys = nil
        }
        if state.phase == .claiming { Task { await claim() } }
    }

    // Runs only from `claiming` — both taps are in. The wrap must come from
    // the pubA the code covered (HomeApproval.openHandover checks).
    private func claim() async {
        guard !claiming else { return }
        claiming = true
        defer { claiming = false }
        stopPolling()
        // This exchange's values, pinned: nothing that happens meanwhile may
        // swap the key the code covered.
        let id = state.id
        guard let keys, let pubA = Data(base64urlEncoded: state.pubA),
              let token = HomeSessionStore.load()?.token else { set(.failed); return }
        let r = await client.approval("POST", HomeClient.approvalPath(id, "claim"), token: token)
        guard r.ok, let wrap = r.string("wrap"),
              let dek = try? HomeApproval.openHandover(wrapB64: wrap, privN: keys, pubA: pubA) else {
            set(.failed)
            return
        }
        self.keys = nil
        do {
            try await adopt(dek)
            set(.claimed)
        } catch {
            set(.failed)
        }
    }

    private func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    nonisolated static func random32() -> Data {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b)
    }
}

// ---- the approving device -------------------------------------------------------

@MainActor
public final class ApprovalInbox: ObservableObject {
    public struct Pending: Equatable {
        public let id: String
        public let commit: String
    }

    /// A request waiting for someone to review it.
    @Published public private(set) var pending: Pending?
    @Published public private(set) var state = ApproverApproval()
    /// 🤖 The device asked again after its code went up here. That code is dead
    /// and never changes under someone's hand, so the screen says so and offers
    /// this one (showNewer).
    @Published public private(set) var newer: Pending?

    private let client: HomeClient
    private var keys: P256.KeyAgreement.PrivateKey?
    private var nonce = Data()
    private var inboxLoop: Task<Void, Never>?
    private var loopInterval: Duration = .seconds(15)
    private var watcher: Task<Void, Never>?
    /// 🤖 Whether the approval screen is up. Set by itself once per
    /// newly-seen request (the screen comes to the person, the way a
    /// "sign-in requested" prompt does on their other devices) and by the
    /// account menu; cleared when the screen closes. Closing never says no.
    @Published public var showing = false
    /// 🤖 Called once per newly-seen waiting request — the Mac raises a local
    /// "A device wants to open your spaces" from it while Eleven isn't frontmost (it has no
    /// APNs; docs/accounts-and-recovery.md § Approval pushes).
    public var onNewRequest: ((String) -> Void)?
    private var announced: Set<String> = []
    /// 🤖 Whether a new request brings the screen up by itself. The Mac says no
    /// while Eleven is behind: the notification is enough.
    public var raisesItself: () -> Bool = { true }

    /// 🤖 Allow hands over the key, so it only counts once the code has been
    /// on screen long enough to be seen: a tap already on its way when the
    /// code lands must not approve. Twin of allowCounts (approvals.js).
    public static let allowWait: Duration = .milliseconds(800)
    private var codeSeenAt: ContinuousClock.Instant?
    private let allowAfter: Duration
    /// The screen came up on a code, or a code came up on the screen.
    public func codeAppeared() { codeSeenAt = .now }

    private let approver: @MainActor () -> String?
    private let watchEvery: Duration

    public convenience init() { self.init(client: HomeClient()) }

    /// `approver` and `watchEvery` are seams for ApprovalInboxTests: the real
    /// ones read this device's saved session and look every two seconds.
    init(client: HomeClient, approver: @escaping @MainActor () -> String? = ApprovalInbox.approverToken,
         watchEvery: Duration = .seconds(2), allowAfter: Duration = ApprovalInbox.allowWait) {
        self.client = client
        self.approver = approver
        self.watchEvery = watchEvery
        self.allowAfter = allowAfter
    }

    /// Something to show: a waiting request, or an exchange under way / just
    /// finished (its closing line stays until dismissed).
    public var hasRequest: Bool { pending != nil || state.phase != .idle }

    /// Only an unlocked device with a SAVED vault approves: it must hold the
    /// DEK the new device will open the vault with.
    static func approverToken() -> String? {
        guard let s = HomeSessionStore.load(), s.dek != nil, s.fresh != true else { return nil }
        return s.token
    }

    /// Poll the inbox every 15 s while the app is in the foreground (and once
    /// at once). Idempotent; false stops it — an exchange already under way
    /// keeps its own short watch.
    /// 🤖 `interval`: 15 s while Eleven is in front; the Mac also keeps a
    /// slower watch in the background (60 s) so it can say a device is asking.
    public func setActive(_ active: Bool, interval: Duration = .seconds(15)) {
        guard active else {
            inboxLoop?.cancel()
            inboxLoop = nil
            return
        }
        if inboxLoop != nil, loopInterval == interval { return }
        inboxLoop?.cancel()
        loopInterval = interval
        inboxLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let inbox = self else { return }
                await inbox.checkInbox()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func checkInbox() async {
        guard state.phase == .idle else { return }
        guard let token = approver() else {
            pending = nil
            return
        }
        let p = await client.pendingApproval(token: token)
        if state.phase == .idle { pending = p.map { Pending(id: $0.id, commit: $0.commit) } }
        if let id = p?.id, !announced.contains(id) {
            announced.insert(id)
            if raisesItself() { showing = true }
            onNewRequest?(id)
        }
    }

    /// The approval screen opened on a waiting request (🤖 no Review tap any
    /// more: opening the screen is the review, and fetching the code shares
    /// nothing; the key only leaves on Allow). Pin the request's commitment
    /// NOW, before our nonce goes out, and check the reveal against this copy,
    /// never against anything the relay says later.
    public func review() async {
        guard let p = pending, state.phase == .idle, let token = approver() else { return }
        state = state.step(.review(id: p.id, commit: p.commit))
        pending = nil
        let priv = P256.KeyAgreement.PrivateKey()
        let nonce = ApprovalRequester.random32()
        keys = priv
        self.nonce = nonce
        let r = await client.approval("POST", HomeClient.approvalPath(p.id, "contribute"), token: token, body: [
            "pub": priv.publicKey.x963Representation.base64urlEncodedString(),
            "nonce": nonce.base64urlEncodedString(),
        ])
        guard state.phase == .contributing, state.id == p.id else { return }
        // 🤖 Replaced while our join was on its way: take up the one that did it.
        if r.status == 404, await moveToNewerRequest(than: p.id, token: token) { return }
        guard state.phase == .contributing, state.id == p.id else { return }
        guard r.ok else { set(r.status == 404 || r.status == 409 ? .expired : .failed); return }
        set(.contributed)
        watcher = Task { [weak self, watchEvery] in
            while !Task.isCancelled {
                try? await Task.sleep(for: watchEvery)
                guard !Task.isCancelled, let self, await self.tick(token: token) else { return }
            }
        }
    }

    // One watch of the exchange; false once there's nothing more to watch.
    private func tick(token: String) async -> Bool {
        guard [.revealing, .comparing].contains(state.phase) else { return false }
        let id = state.id
        let r = await client.approval("GET", HomeClient.approvalPath(id), token: token)
        guard [.revealing, .comparing].contains(state.phase), state.id == id else { return false }
        // 🤖 No code yet: a newer request beats waiting on this one, or saying it's gone.
        if state.phase == .revealing, r.status == 404 || (r.ok && r.string("pub_n") == nil),
           await moveToNewerRequest(than: id, token: token) { return false }
        guard [.revealing, .comparing].contains(state.phase), state.id == id else { return false }
        if r.status == 404 { set(.expired); return false }
        if r.ok, state.phase == .revealing, let pubN = r.string("pub_n"), let nonceN = r.string("nonce_n"),
           let keys {
            let pubNData = Data(base64urlEncoded: pubN) ?? Data()
            let nonceNData = Data(base64urlEncoded: nonceN) ?? Data()
            let commitOK = pubNData.count == 65 && nonceNData.count == 32 &&
                HomeApproval.commit(pubN: pubNData, nonceN: nonceNData).base64urlEncodedString() == state.commit
            guard commitOK else {
                // Not what this device pinned: refuse outright (no Approve
                // button exists for it) and decline it for the other side.
                set(.revealed(commitOK: false, code: "", label: "", pubN: ""))
                Task { [client] in _ = await client.approval("DELETE", HomeClient.approvalPath(id), token: token) }
                return false
            }
            let code = HomeApproval.code(pubN: pubNData, nonceN: nonceNData,
                                         pubA: keys.publicKey.x963Representation, nonceA: nonce)
            let label = HomeApproval.openLabel(r.string("label") ?? "", privA: keys)
            set(.revealed(commitOK: true, code: code, label: label, pubN: pubN))
        }
        // Keep watching while comparing, so a withdrawn request doesn't linger.
        return [.revealing, .comparing].contains(state.phase)
    }

    /// 🤖 No code yet, and something newer is waiting. The person started over
    /// on the new device: a reload replaced this request (gone, 404), or
    /// signing in again left it behind. Either way it will never show a code,
    /// so decline it and take up the newer one.
    private func moveToNewerRequest(than id: String, token: String) async -> Bool {
        let phase = state.phase // contributing or revealing: no code on screen yet
        guard let p = await client.pendingApproval(token: token, after: id),
              state.phase == phase, state.id == id else { return false }
        Task { [client] in _ = await client.approval("DELETE", HomeClient.approvalPath(id), token: token) }
        set(.restart)
        // The open screen reviews whatever becomes pending, so there's nothing
        // to announce; with it closed, the next inbox look announces this one.
        if showing { announced.insert(p.id) }
        pending = Pending(id: p.id, commit: p.commit)
        return true
    }

    /// The person tapped Allow: the DEK, wrapped to the new device's key
    /// FROM our committed key.
    public func approve() async {
        guard let codeSeenAt, codeSeenAt.duration(to: .now) >= allowAfter else { return }
        guard state.phase == .comparing, let keys, let session = HomeSessionStore.load(),
              let dek = session.dek, let pubN = Data(base64urlEncoded: state.pubN) else { return }
        let id = state.id
        set(.approve)
        // The DEK handed over must open the account's vault as it stands now.
        guard let fetch = try? await client.fetchBlob(token: session.token),
              (try? HomeVault.openRawObject(fetch.bytes, dek: dek)) != nil,
              let wrap = try? HomeApproval.wrapForNewDevice(dek: dek, pubN: pubN, privA: keys) else {
            set(.failed)
            return
        }
        let r = await client.approval("POST", HomeClient.approvalPath(id, "approve"), token: session.token,
                                      body: ["wrap": wrap])
        set(r.ok ? .approved : (r.status == 404 ? .expired : .failed))
    }

    /// The secondary button: "Not me" says no to the request (the other side
    /// sees "said no") and the screen shows "Blocked"; on a closing line it
    /// puts the screen away.
    public func decline() {
        let id = state.phase == .idle ? pending?.id : state.id
        if [.idle, .contributing, .revealing, .comparing].contains(state.phase) {
            if let id, let token = HomeSessionStore.load()?.token {
                Task { [client] in _ = await client.approval("DELETE", HomeClient.approvalPath(id), token: token) }
            }
            pending = nil
            set(.declined)
            return
        }
        close()
    }

    /// 🤖 Put the approval screen away. A finished exchange is cleared; one
    /// still under way keeps running (its own short watch) so the account
    /// menu can bring the screen back to it.
    public func close() {
        showing = false
        if !state.isActive { dismiss() }
    }

    public func dismiss() {
        watcher?.cancel()
        watcher = nil
        keys = nil
        state = ApproverApproval()
        (pending, newer, codeSeenAt) = (nil, nil, nil)
        Task { [weak self, watchEvery] in
            try? await Task.sleep(for: watchEvery)
            await self?.checkInbox()
        }
    }

    private func set(_ ev: ApproverApproval.Event) {
        state = state.step(ev)
        if state.phase == .comparing { codeAppeared() }
        guard !state.isActive else { return }
        watcher?.cancel()
        watcher = nil
        keys = nil
        // 🤖 It ended with the screen put away, so nobody is reading its
        // closing line. Clear it: checkInbox only looks while idle, so a
        // finished exchange left here would hide every later request.
        if !showing, state.phase != .idle { dismiss() }
        if state.phase == .expired { lookForNewer() }
    }

    /// 🤖 While "That request is no longer open" is up: has the device asked again?
    private func lookForNewer() {
        guard let token = approver() else { return }
        let id = state.id
        watcher = Task { [weak self, client, watchEvery] in
            while !Task.isCancelled {
                let p = await client.pendingApproval(token: token, after: id)
                guard !Task.isCancelled, let self, self.state.phase == .expired, self.state.id == id else { return }
                if let p {
                    self.announced.insert(p.id)
                    self.newer = Pending(id: p.id, commit: p.commit)
                    return
                }
                try? await Task.sleep(for: watchEvery)
            }
        }
    }

    /// "Show the new code": the open screen reviews whatever becomes pending.
    public func showNewer() {
        guard state.phase == .expired, let p = newer else { return }
        watcher?.cancel()
        watcher = nil
        newer = nil
        state = ApproverApproval()
        pending = p
    }
}
