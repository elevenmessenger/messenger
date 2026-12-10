import CryptoKit
import Foundation

// Thin REST client for the lchat HTTP API. Every data endpoint is token-gated; the
// device token rides in the query string (GET) or JSON body (POST), exactly as the
// web client sends it. The server only ever sees ciphertext, opaque blob ids, and
// wrapped key blobs it cannot open.
public struct LChatAPI {
    public let baseURL: URL
    public let token: String
    let session: URLSession  // internal: SealedBranding.swift shares it

    public init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
        self.session = Self.sharedSession
    }

    /// One session for every LChatAPI value. LChatAPI is built freely (ThreadStore
    /// builds one per access), and each used to mint its own URLSession — its own
    /// connection pool, so nearly every request paid a fresh TCP + TLS handshake.
    /// One session keeps connections warm across all of them; SystemWake flushes
    /// it when the machine wakes, so nothing waits on a connection that died
    /// during sleep.
    static let sharedSession = URLSession(configuration: .default)

    init(baseURL: URL, token: String, session: URLSession) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    // MARK: Identity / roster

    /// Registers (idempotently) this device's user public key in the roster.
    /// `bindMac` is the key-transparency binding (#573) — HMAC of the key under
    /// the invite secret T, so the inviter can verify it. Empty for add-device /
    /// pre-KT (the server treats "" as absent).
    public func ensurePubkey(_ publicKey: String, bindMac: String = "") async {
        await postJSON("/api/pubkey", ["token": token, "public_key": publicKey, "bind_mac": bindMac])
    }

    public func roster() async -> [RosterEntry] {
        struct Resp: Codable { let roster: [RosterEntry]? }
        return (try? await getJSON("/api/roster", Resp.self))?.roster ?? []
    }

    // MARK: Threads / keys

    public func threads() async -> [ServerThread] {
        struct Resp: Codable { let threads: [ServerThread]? }
        return (try? await getJSON("/api/threads", Resp.self))?.threads ?? []
    }

    /// The community directory: every open group, joined or not, each with its
    /// instance-key-encrypted open_key (mirrors the web's showDiscover fetch).
    public func openThreads() async -> [OpenThreadRow] {
        struct Resp: Codable { let threads: [OpenThreadRow]? }
        return (try? await getJSON("/api/threads/open", Resp.self))?.threads ?? []
    }

    /// The access levels, personalised (our wrapped key copies ride along).
    public func tiers() async -> [TierRow] {
        struct Resp: Codable { let tiers: [TierRow]? }
        return (try? await getJSON("/api/tiers", Resp.self))?.tiers ?? []
    }

    /// Ask current holders to wrap an access level's key to us (keyless prod).
    public func nudgeTier(_ tier: String) async {
        _ = await postJSON("/api/tiers/\(tier)/nudge", ["token": token])
    }

    // MARK: Paid access levels (member side, internal/messenger/subscriptions.go)

    /// A billing action's outcome: a hosted URL to send the member to (Stripe
    /// checkout or the billing portal), a plain success (change/cancel), or a
    /// failure. Mirrors the web's billingPost, which follows `url` when present.
    public enum BillingResult { case url(URL), ok, failed }

    /// Start checkout for a sellable level. On success returns the hosted
    /// payment URL; entitlement is granted by the webhook once payment clears.
    public func subscribeTier(_ id: String) async -> BillingResult {
        await billingPost("/api/tiers/\(id)/subscribe", ["token": token])
    }

    /// Switch an existing subscription to another sellable level (Stripe
    /// prorates). Returns .ok / .failed — no redirect.
    public func changeTier(from: String, to: String) async -> BillingResult {
        await billingPost("/api/tiers/\(from)/change", ["token": token, "to_tier": to])
    }

    /// Cancel at period end — access continues until the paid period runs out.
    public func cancelTierSub(_ id: String) async -> BillingResult {
        await billingPost("/api/tiers/\(id)/cancel-subscription", ["token": token])
    }

    /// Resume an ending subscription: un-cancels the SAME subscription (no new
    /// checkout, no new charge). Returns .ok / .failed.
    public func resumeTier(_ id: String) async -> BillingResult {
        await billingPost("/api/tiers/\(id)/resume", ["token": token])
    }

    /// Open the Stripe billing portal (card / invoices / cancellation). Returns
    /// the portal URL to send the member to.
    public func tierPortal(_ id: String) async -> BillingResult {
        await billingPost("/api/tiers/\(id)/portal", ["token": token])
    }

    /// POST a billing action, checking the status and following a `{url}` body.
    /// Strict about status (unlike postJSON) so a 4xx never reads as success.
    private func billingPost(_ path: String, _ body: [String: Any]) async -> BillingResult {
        guard let url = URL(string: path, relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respBody, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return .failed }
        struct R: Codable { let url: String? }
        if let s = (try? JSONDecoder().decode(R.self, from: respBody))?.url,
           !s.isEmpty, let u = URL(string: s) {
            return .url(u)
        }
        return .ok
    }

    /// Self-serve join an open group. True only on a real 200 — a 403 (the
    /// group closed while the sheet was up) must not read as joined.
    public func joinThread(_ thread: String) async -> Bool {
        guard let url = URL(string: "api/threads/\(thread)/join", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: ["token": token]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// The caller's wrapped instance key (for member avatars), or nil if not granted.
    public func instanceKeyWrapped() async -> String? {
        struct Resp: Codable { let wrapped: String? }
        let wrapped = (try? await getJSON("/api/instance-key", Resp.self))?.wrapped
        return (wrapped?.isEmpty ?? true) ? nil : wrapped
    }

    /// Full instance-key state: our wrapped copy (if granted) plus who already
    /// holds one — the web's setupInstanceKey inputs. `have` empty and no
    /// wrapped copy means nobody has minted the key yet (a brand-new space).
    public func instanceKeyStatus() async -> (wrapped: String?, have: [String])? {
        struct Resp: Codable { let wrapped: String?; let have: [String]? }
        guard let r = try? await getJSON("/api/instance-key", Resp.self) else { return nil }
        return ((r.wrapped?.isEmpty ?? true) ? nil : r.wrapped, r.have ?? [])
    }

    /// Grant the instance key to members: [{user_id, wrapped}] where each
    /// wrapped blob is the key ECIES-wrapped to that member's pubkey — the
    /// server stores blobs it can't open (mirrors the web's grantInstanceKeyTo).
    /// True only on a REAL 200 — callers publish labels under this key, so a
    /// swallowed 4xx/5xx must not read as success.
    @discardableResult
    public func grantInstanceKey(_ grants: [[String: String]]) async -> Bool {
        guard let url = URL(string: "api/instance-key", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject:
                  ["token": token, "grants": grants]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Ask any online instance-key holder to wrap the key to us — the web's
    /// keyless self-heal (shell.js setupInstanceKey → /api/instance-key/nudge).
    /// The token rides the query string: that's the only place the handler
    /// looks (internal/messenger/server.go nudgeInstanceKey), unlike the JSON-body POSTs above.
    public func nudgeInstanceKey() async {
        var comps = URLComponents(url: baseURL.appending(path: "api/instance-key/nudge"),
                                  resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        _ = try? await session.data(for: req)
    }

    /// The space's connected third-party services (connect.go): the set the
    /// pickers gate service apps on (AppRegistry.updateConnected). nil on a
    /// network error so callers keep what they hold.
    public func connectedServices() async -> Set<String>? {
        struct Resp: Codable { let services: [String]? }
        guard let r = try? await getJSON("/api/connected", Resp.self) else { return nil }
        return Set(r.services ?? [])
    }

    /// The instance's hidden space thread backing space-wide app installs
    /// (internal/messenger/spacethread.go): (id, its open_key — the thread key wrapped under the
    /// INSTANCE key) once created, or (nil, "") when no space thread exists
    /// yet ({} on the wire). nil on a network error, so callers keep held
    /// state instead of reading a blip as "no installs".
    public func spaceThread() async -> (id: String?, openKey: String)? {
        struct Resp: Codable { let id: String?; let open_key: String? }
        guard let r = try? await getJSON("/api/space-thread", Resp.self) else { return nil }
        guard let id = r.id, !id.isEmpty else { return (nil, "") }
        return (id, r.open_key ?? "")
    }

    /// Messages in a thread after a cursor id — used to count unread (the feed
    /// itself is rendered by the webview).
    public func messages(thread: String, after: Int64) async -> [ServerMessage] {
        struct Resp: Codable { let messages: [ServerMessage]? }
        let items = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "thread", value: thread),
            URLQueryItem(name: "after", value: String(after)),
        ]
        return (try? await getJSON("/api/messages", Resp.self, query: items))?.messages ?? []
    }

    /// The instance's signed checkpoint chain past `after` (a checkpoint row id),
    /// plus its current checkpoint public key — the tamper-evidence poll
    /// (docs/tamper-evidence.md, #573). Returns nil on a network error (the
    /// monitor treats that as "nothing to conclude" and retries). Verification
    /// is on the body, so no HTTP-status check is needed here.
    public func checkpoints(after: Int64) async -> CheckpointsResponse? {
        let items = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "after", value: String(after)),
        ]
        return try? await getJSON("/api/checkpoints", CheckpointsResponse.self, query: items)
    }

    /// Merkle inclusion proofs that a message is committed to the chain
    /// (docs/tamper-evidence.md client sampling). Returns every committed
    /// journal event of msgID with its audit path, plus committed_to. nil on a
    /// network error (the monitor treats that as "nothing to conclude").
    public func checkpointProof(msgID: Int64) async -> CheckpointProofResponse? {
        let items = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "msg", value: String(msgID)),
        ]
        return try? await getJSON("/api/checkpoint-proof", CheckpointProofResponse.self, query: items)
    }

    /// The page of messages immediately older than `before` (ascending) —
    /// scroll-back pagination, mirroring the web's loadOlder.
    public func messagesBefore(thread: String, before: Int64) async -> [ServerMessage] {
        struct Resp: Codable { let messages: [ServerMessage]? }
        let items = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "thread", value: thread),
            URLQueryItem(name: "before", value: String(before)),
        ]
        return (try? await getJSON("/api/messages", Resp.self, query: items))?.messages ?? []
    }

    /// Why createThread failed: .dmsClosed = the target's DM door is shut
    /// (403 {"error":"dms closed"}, issue #578 — admins and bots pass
    /// server-side), so callers can answer with honest copy; anything else
    /// stays a generic failure.
    public enum CreateThreadError: Error { case dmsClosed, failed }

    /// Creates a thread (self/dm/group) with the per-member wrapped keys. Returns the
    /// new (or, for a deduped DM, existing) thread id. `members` is [{user_id, wrapped}].
    public func createThread(kind: String, nameBlob: String, members: [[String: String]],
                             openKey: String = "") async -> Result<String, CreateThreadError> {
        struct Resp: Codable { let thread_id: String?; let error: String? }
        var body: [String: Any] = ["token": token, "kind": kind, "name_blob": nameBlob, "members": members]
        if !openKey.isEmpty {
            // An open community group: the thread key encrypted under the
            // instance key, so any member can discover + self-join later.
            body["visibility"] = "open"
            body["open_key"] = openKey
        }
        guard let url = URL(string: "/api/threads", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return .failure(.failed) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respData, _) = try? await session.data(for: req),
              let r = try? JSONDecoder().decode(Resp.self, from: respData) else { return .failure(.failed) }
        if let tid = r.thread_id { return .success(tid) }
        return .failure((r.error ?? "").contains("dms closed") ? .dmsClosed : .failed)
    }

    /// Schedule an encrypted event for future delivery into a thread (the web's
    /// ctx.schedule wire: POST /api/schedule). The server holds only ciphertext
    /// plus (thread, time) — the accepted timing trade-off of real alerts — and
    /// delivers the blob as a normal message at the due moment. `deliverAt` is
    /// unix SECONDS (the wire's unit; callers hold epoch ms). Returns the
    /// schedule id (for cancel), or nil — a failed schedule is the offline
    /// fallback path, not an error.
    public func schedule(thread: String, deliverAt: Int64, blob: String) async -> String? {
        struct Resp: Codable { let id: String? }
        let body: [String: Any] = ["token": token, "thread_id": thread, "deliver_at": deliverAt, "blob": blob]
        guard let url = URL(string: "/api/schedule", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respData, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let r = try? JSONDecoder().decode(Resp.self, from: respData) else { return nil }
        return r.id
    }

    /// One thread's encrypted mini-app state snapshot (GET
    /// /api/threads/{id}/state) — the slot-"apps" blob the web saves so a
    /// client can seed its fold without re-reading the whole log. version 0 +
    /// empty blob = nothing saved yet.
    public func threadState(thread: String, slot: String) async -> (blob: String, version: Int64)? {
        struct Resp: Codable { let blob: String?; let version: Int64? }
        let items = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "slot", value: slot),
        ]
        guard let r = try? await getJSON("/api/threads/\(thread)/state", Resp.self, query: items)
        else { return nil }
        return (r.blob ?? "", r.version ?? 0)
    }

    /// Post one encrypted message over REST — the socketless path (the share
    /// extension, and thread-creation flows that write before any feed is
    /// open). The hub still broadcasts to every member. Token in the query,
    /// like sendViaREST — postMessage reads it there, not from the body.
    @discardableResult
    public func postMessage(thread: String, blob: String) async -> Bool {
        var comps = URLComponents(url: baseURL.appending(path: "/api/messages"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url,
              let data = try? JSONSerialization.data(withJSONObject:
                  ["thread_id": thread, "blob": blob]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 300
    }

    /// Cancel a pending schedule by the id schedule() returned (the web's
    /// ctx.unschedule wire: DELETE /api/schedule/{id}).
    @discardableResult
    public func unschedule(_ sid: String) async -> Bool {
        var comps = URLComponents(url: baseURL.appending(path: "/api/schedule/\(sid)"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Update the admin group settings, merging over the current trio (the
    /// server's setGroup clears any field it isn't sent — the web's
    /// saveGroupSettings does the same GET+merge). Admin: the device token's
    /// user holds the role.
    public func setGroupSettings(name: String? = nil, adminEmail: String? = nil) async -> Bool {
        // setGroup clears any field it isn't sent, so a change to ONE field
        // must carry the current other two — which means the read has to work.
        // It didn't: there is no GET /api/admin/group (internal/messenger/server.go registers POST
        // only), so `current` was always empty and every write went out with
        // an empty name, which the server rejects outright ("name must be
        // 1-60 characters"). Two bugs in one: setting the contact email could
        // never succeed on native (Eleven's setup conversation answered every
        // address with "Something went wrong saving that"), and a name change
        // silently cleared any email already stored.
        //
        // The trio lives on the MEMBER read instead — /api/group?token=…,
        // where the admin fields are member-gated (getGroup) — which is
        // exactly what the web bridge reads (shell.js groupInfo).
        struct Trio: Codable {
            let name: String?; let name_set: Bool?
            let admin_name: String?; let admin_email: String?
        }
        let current = try? await getJSON("/api/group", Trio.self)
        // chosenName, not the raw field: an unnamed space reports the
        // compiled-in default, and carrying that would silently adopt "lchat"
        // as this space's chosen name. Empty fails the write instead — honest,
        // and unreachable from the setup conversation, which names the space
        // before it asks anything else.
        let body: [String: Any] = [
            "name": name ?? Self.chosenName(current?.name, nameSet: current?.name_set),
            "admin_name": current?.admin_name ?? "",
            "admin_email": adminEmail ?? (current?.admin_email ?? ""),
        ]
        return await postAdmin("/api/admin/group", body)
    }

    /// POST /api/admin/settings (user_invites, setup_complete, …).
    public func setAdminSettings(_ fields: [String: Any]) async -> Bool {
        await postAdmin("/api/admin/settings", fields)
    }

    private func postAdmin(_ path: String, _ body: [String: Any]) async -> Bool {
        guard let url = URL(string: path, relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Pin/unpin a chat for this user — a per-user marker the server syncs across
    /// the user's devices and floats to the top of their list.
    public func setPinned(thread: String, pinned: Bool) async {
        await postJSON("/api/threads/\(thread)/pinned", ["token": token, "pinned": pinned])
    }

    public enum PinOrderResult { case saved, unsupported, failed }

    public func setPinnedOrder(_ ids: [String]) async -> PinOrderResult {
        guard let url = URL(string: "api/pinned-order", relativeTo: baseURL),
              let body = try? JSONSerialization.data(withJSONObject: ["token": token, "thread_ids": ids]) else { return .failed }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (_, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .failed }
        if status == 404 || status == 405 { return .unsupported }
        return (200..<300).contains(status) ? .saved : .failed
    }

    /// Close (hidden=true) / reopen (hidden=false) a chat for this user — a per-user
    /// marker synced across their devices; a closed chat drops off the list.
    public func setHidden(thread: String, hidden: Bool) async {
        await postJSON("/api/threads/\(thread)/hidden", ["token": token, "hidden": hidden])
    }

    /// Mute/unmute a chat for this user — a per-user marker synced across their
    /// devices. While muted the SERVER skips every push for the thread; clients
    /// drop the unread dot and show the slashed bell instead.
    public func setMuted(thread: String, muted: Bool) async {
        await postJSON("/api/threads/\(thread)/muted", ["token": token, "muted": muted])
    }

    /// Advance this user's read watermark for a thread — per-user, synced across
    /// their devices ("read here, read everywhere"). Forward-only server-side, so
    /// a stale write from a lagging device never regresses it.
    public func setRead(thread: String, lastReadAt: Int64) async {
        await postJSON("/api/threads/\(thread)/read", ["token": token, "last_read_at": lastReadAt])
    }

    /// The OpenGraph card for a posted URL — the ONE deliberate E2E exception
    /// (internal/unfurl): the server fetches the page to build the card, so it sees
    /// the URL (never message text). Returns nil when the fetch failed or the
    /// page offered nothing worth showing.
    /// The shared fetch service this instance points at, if any — set from
    /// FeatureGates by the store. Unfurls prefer it (identity-free: no token
    /// rides along, and card images come back as its signed /img proxy URLs),
    /// falling back to the instance's own unfurler on any transport failure.
    public var fetchURL: String = ""

    public func unfurl(_ url: URL) async -> LinkPreview? {
        struct Resp: Decodable {
            let url: String?
            let title: String?
            let description: String?
            let image: String?
            let ok: Bool?
        }
        var r: Resp?
        // The explicit field (tests) wins; otherwise the registry entry the
        // store latched from FeatureGates — every LChatAPI copy for this
        // instance routes alike, however it was constructed.
        let svc = !fetchURL.isEmpty ? fetchURL
            : FetchService.shared.url(forInstanceHost: baseURL.host ?? "")
        if !svc.isEmpty,
           let query = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
           let data = await fetchServiceGET(svc, "/api/unfurl?url=" + query) {
            // A decoded answer — even ok:false — is real (the page offered
            // nothing); only transport failures fall through to the instance.
            r = try? JSONDecoder().decode(Resp.self, from: data)
        }
        if r == nil {
            let items = [
                URLQueryItem(name: "token", value: token),
                URLQueryItem(name: "url", value: url.absoluteString),
            ]
            r = try? await getJSON("/api/unfurl", Resp.self, query: items)
        }
        guard let r, r.ok == true, let title = r.title, !title.isEmpty else { return nil }
        return LinkPreview(url: URL(string: r.url ?? "") ?? url, title: title,
                           description: r.description ?? "", imageURL: URL(string: r.image ?? ""))
    }

    /// One GET against the shared fetch service (docs/fetch.md), handling its
    /// optional hashcash admission: a 401 carries {pow:{challenge,bits}} —
    /// grind SHA-256(challenge ":" nonce) to `bits` leading zeros off-actor,
    /// retry with the solution, and keep the returned ticket (process-wide,
    /// FetchTickets) so it's one solve per ~hour, not per request. Query
    /// params, matching the web client. nil = transport failure or non-200,
    /// which callers treat as "fall back to the instance".
    func fetchServiceGET(_ base: String, _ path: String) async -> Data? {
        let sep = path.contains("?") ? "&" : "?"
        func get(_ extra: String) async -> (Data, HTTPURLResponse)? {
            guard let u = URL(string: base + path + extra),
                  let (data, resp) = try? await session.data(from: u),
                  let http = resp as? HTTPURLResponse else { return nil }
            if let t = http.value(forHTTPHeaderField: "X-Fetch-Ticket"), !t.isEmpty {
                FetchService.shared.setTicket(t, for: base)
            }
            return (data, http)
        }
        let ticket = FetchService.shared.ticket(for: base)
        let extra = ticket.isEmpty ? "" :
            sep + "ticket=" + (ticket.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        guard var (data, http) = await get(extra) else { return nil }
        if http.statusCode == 401 {
            struct Gate: Decodable {
                struct Pow: Decodable { let challenge: String; let bits: Int }
                let pow: Pow?
            }
            guard let pow = (try? JSONDecoder().decode(Gate.self, from: data))?.pow else { return nil }
            let nonce = await Task.detached(priority: .userInitiated) {
                var n = 0
                while !LChatAPI.powSolves(pow.challenge, String(n), pow.bits) { n += 1 }
                return n
            }.value
            let solved = sep + "pow=" +
                (pow.challenge.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") +
                "&nonce=\(nonce)"
            guard let again = await get(solved) else { return nil }
            (data, http) = again
        }
        return http.statusCode == 200 ? data : nil
    }

    /// SHA-256(challenge ":" nonce) clears `bits` leading zero bits — the
    /// same check as the server's (fetchpow.go) and home's space-creation gate.
    static func powSolves(_ challenge: String, _ nonce: String, _ bits: Int) -> Bool {
        var count = 0
        for b in SHA256.hash(data: Data((challenge + ":" + nonce).utf8)) {
            if b == 0 { count += 8; continue }
            var mask: UInt8 = 0x80
            while mask != 0 {
                if b & mask != 0 { return count >= bits }
                count += 1
                mask >>= 1
            }
        }
        return count >= bits
    }

    /// The instance's display name, or "" when it was never named, so callers
    /// fall back to the host instead of parroting the compiled-in default.
    /// The server's `name_set` flag is the authority (an admin-chosen name —
    /// even literally "lchat" — always shows); the literal check is only the
    /// degraded path for older servers that don't send the flag.
    public func groupName() async -> String {
        struct Resp: Codable { let name: String?; let name_set: Bool?; let sealed: Bool? }
        guard let r = try? await getJSON("/api/group", Resp.self, authed: false) else { return "" }
        // Sealed branding (docs/no-plaintext.md): the readable name lives in a
        // blob this build can't open yet — degrade to "" so callers use their
        // host fallback rather than parroting the server's compiled-in default.
        if r.sealed == true { return "" }
        return Self.chosenName(r.name, nameSet: r.name_set)
    }

    /// 🤖 Whether this space's links apex serves short invite links
    /// (docs/short-links.md) — a yes/no only: the short form itself comes from
    /// the instance origin + the compiled apex list (InviteLink.swift), so a
    /// lying server can't steer an invite's secret anywhere else. False on any
    /// failure, which just means a long link.
    public func shortLinksLive() async -> Bool {
        struct Resp: Codable { let short_links: Bool? }
        let r = try? await getJSON("/api/group", Resp.self, authed: false)
        return r?.short_links == true
    }

    /// Public per-instance branding: the display name ("" when never named —
    /// see groupName) plus whether a server photo is set. Both are public
    /// (shown during add-a-chat, before any key exists). `sealed` tells a
    /// key-holding caller to take the decrypting path instead
    /// (SealedBranding.swift); keyless callers just render the fallbacks.
    public func serverInfo() async -> (name: String, hasAvatar: Bool, sealed: Bool) {
        struct Resp: Codable { let name: String?; let name_set: Bool?; let avatar: Bool?; let sealed: Bool? }
        let r = try? await getJSON("/api/group", Resp.self, authed: false)
        // Sealed: no readable name, and the photo endpoint serves ciphertext —
        // report unnamed + photoless so keyless surfaces degrade gracefully.
        if r?.sealed == true { return ("", false, true) }
        return (Self.chosenName(r?.name, nameSet: r?.name_set), r?.avatar ?? false, false)
    }

    static func chosenName(_ name: String?, nameSet: Bool?) -> String {
        let n = name ?? ""
        if let nameSet { return nameSet ? n : "" }
        return n == "lchat" ? "" : n // pre-name_set servers: filter the default
    }

    /// Per-instance feature gates (admin-set, default on): whether this space
    /// offers bot creation, apps, and AI replies. They ride the member-gated
    /// part of /api/group, so this read is authed; optionals in the decode so
    /// servers that predate the gates (and failed fetches) read as enabled.
    /// The server enforces each gate — these only hide entry points.
    public struct FeatureGates: Sendable {
        public let botsEnabled: Bool
        public let appsEnabled: Bool
        public let aiEnabled: Bool
        /// The fetch service this instance prefers for unfurls (docs/fetch.md):
        /// "" = the instance says unfurl locally; nil = the gates read itself
        /// failed (keep whatever routing we already hold — a network blip must
        /// not silently reroute unfurls).
        public let fetchURL: String?
    }

    public func featureGates() async -> FeatureGates {
        struct Resp: Codable {
            let bots_enabled: Bool?; let apps_enabled: Bool?; let ai_enabled: Bool?
            let fetch_url: String?
        }
        let r = try? await getJSON("/api/group", Resp.self)
        return FeatureGates(botsEnabled: r?.bots_enabled ?? true,
                            appsEnabled: r?.apps_enabled ?? true,
                            aiEnabled: r?.ai_enabled ?? true,
                            fetchURL: r == nil ? nil : (r?.fetch_url ?? ""))
    }

    /// The plan context Eleven's closing plans beat needs (the web page gets
    /// both injected as __ENTITLEMENT__ / __HOME_ORIGIN__): the cloud plan
    /// flag ("free" / "paid" / "demo"; "" on self-hosted or older servers)
    /// and this space's home server. Member-gated /api/group, so authed.
    /// Display only — nil home means "no plans page to point at".
    public func planContext() async -> (entitlement: String, home: URL?) {
        struct Resp: Codable { let entitlement: String?; let home_origin: String? }
        let r = try? await getJSON("/api/group", Resp.self)
        let home = (r?.home_origin).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return (r?.entitlement ?? "", home)
    }

    /// The instance's public branding photo bytes, or nil if none is set. Served
    /// in the clear (no key exists yet at add-a-chat time), so this needs no token.
    public func serverAvatar(refresh: Bool = false) async -> Data? {
        guard let url = URL(string: "/api/server-avatar", relativeTo: baseURL) else { return nil }
        // A just-completed upload must bypass the endpoint's 60-second cache.
        let request = URLRequest(url: url,
                                 cachePolicy: refresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy)
        guard let (data, resp) = try? await session.data(for: request),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              !data.isEmpty,
              // Sealed-branding ciphertext, not an image — callers would just
              // fail the decode; skip it explicitly.
              http.value(forHTTPHeaderField: "Content-Type") != "application/vnd.lchat.sealed"
        else { return nil }
        return data
    }

    // MARK: Plumbing

    func getJSON<T: Decodable>(
        _ path: String, _ type: T.Type, query: [URLQueryItem]? = nil, authed: Bool = true
    ) async throws -> T {
        var comps = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        comps.queryItems = query ?? (authed ? [URLQueryItem(name: "token", value: token)] : nil)
        // Host + path — never the query (it carries the token). The host is
        // what tells a multi-space burst apart from one store stampeding.
        let span = Perf.begin("api.get", slowMs: 1000)
        defer { span.end("\(baseURL.host ?? "?") \(path)") }
        let (data, _) = try await session.data(from: comps.url!)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Create a member invite (a pending DM + join link): all blobs are
    /// opaque to the server. Returns (thread_id, nil) or (nil, error text —
    /// e.g. the admin has inviting turned off).
    public func createUserInvite(labelBlob: String, id: String, wrapped: String,
                                 selfWrapped: String, claimHash: String)
        async -> (threadID: String?, userID: String?, error: String?) {
        guard let url = URL(string: "api/invites", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: [
                  "token": token, "label_blob": labelBlob, "id": id,
                  "wrapped": wrapped, "self_wrapped": selfWrapped,
                  "claim_hash": claimHash,
              ]) else { return (nil, nil, "bad request") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (body, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return (nil, nil, "network error") }
        struct R: Codable { var thread_id: String?; var user_id: String?; var error: String? }
        let r = try? JSONDecoder().decode(R.self, from: body)
        guard http.statusCode == 200, let tid = r?.thread_id else {
            return (nil, nil, r?.error ?? "invite failed")
        }
        return (tid, r?.user_id, nil)
    }

    /// Publish the caller's display name — encrypted under the instance key
    /// (the server blanks the plaintext label once one is set this way).
    @discardableResult
    public func postLabel(labelBlob: String) async -> Bool {
        await postJSON("api/label", ["token": token, "label_blob": labelBlob], requireSuccess: true)
    }

    /// Upload already-encrypted bytes and get back the blob id. No thread
    /// param: an avatar belongs to the member, not to a conversation, and it
    /// is sealed under the INSTANCE key so every member can open it.
    public func uploadBlob(_ encrypted: Data) async -> String? {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("api/upload"),
                                        resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        guard let (data, resp) = try? await session.upload(for: req, from: encrypted),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Resp: Codable { let id: String? }
        return (try? JSONDecoder().decode(Resp.self, from: data))?.id
    }

    /// Point the caller's profile photo at an uploaded blob. `altBlob` is the
    /// photo's description, encrypted under the instance key like the label —
    /// the server stores both as opaque strings. An empty blobID clears the
    /// photo. Server caps: blob id 200 chars, alt blob 4096.
    public func postAvatar(blobID: String, altBlob: String = "") async -> Bool {
        await postJSON("api/avatar", ["token": token, "blob_id": blobID, "alt_blob": altBlob], requireSuccess: true)
    }

    /// The caller's sealed per-viewer names blob (#577) and its version ("",
    /// 0 when never set). nil when the fetch failed — distinct from empty, so
    /// a network blip can never be mistaken for "no nicknames" and overwritten.
    /// Hand-rolled rather than getJSON: the status must be checked, or a JSON
    /// error body ({"error": …} on 403/500) decodes as an all-nil Resp and
    /// masquerades as "never set" — the exact wipe this contract exists to stop.
    public func nicknames() async -> (blob: String, version: Int64)? {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("api/nicknames"),
                                        resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Resp: Codable { let nicknames_blob: String?; let version: Int64? }
        guard let r = try? JSONDecoder().decode(Resp.self, from: data) else { return nil }
        return (r.nicknames_blob ?? "", r.version ?? 0)
    }

    public enum NicknamesPost { case ok(Int64), conflict, failed }

    /// Store the sealed nicknames blob with compare-and-swap: `version` is
    /// what the caller last read. .conflict means another device wrote in
    /// between — re-read, replay the pending ops, retry.
    public func postNicknames(blob: String, version: Int64) async -> NicknamesPost {
        guard let url = URL(string: "api/nicknames", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject:
                ["token": token, "nicknames_blob": blob, "version": version]) else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (body, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return .failed }
        struct Resp: Codable { let version: Int64? }
        let v = (try? JSONDecoder().decode(Resp.self, from: body))?.version
        if code == 200 { return .ok(v ?? version + 1) }
        if code == 409 { return .conflict }
        return .failed
    }

    /// The caller's sealed moderation-prefs blob (muted people, #578) and its
    /// version — the exact contract nicknames() has, including the nil-vs-empty
    /// distinction (nil = fetch failed, never mistake it for "nothing muted").
    public func prefs() async -> (blob: String, version: Int64)? {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("api/prefs"),
                                        resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Resp: Codable { let prefs_blob: String?; let version: Int64? }
        guard let r = try? JSONDecoder().decode(Resp.self, from: data) else { return nil }
        return (r.prefs_blob ?? "", r.version ?? 0)
    }

    /// Store the sealed prefs blob — the same compare-and-swap contract (and
    /// result shape) as postNicknames: .conflict means re-read and replay.
    public func postPrefs(blob: String, version: Int64) async -> NicknamesPost {
        guard let url = URL(string: "api/prefs", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject:
                ["token": token, "prefs_blob": blob, "version": version]) else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (body, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return .failed }
        struct Resp: Codable { let version: Int64? }
        let v = (try? JSONDecoder().decode(Resp.self, from: body))?.version
        if code == 200 { return .ok(v ?? version + 1) }
        if code == 409 { return .conflict }
        return .failed
    }

    /// fileReport's outcome: .tooMany is the server's 5-reports-an-hour brake
    /// (429) — the one refusal with its own inline copy.
    public enum ReportResult { case ok, tooMany, failed }

    /// Report a member to the space's admins (POST /api/reports, issue #578).
    /// Each blob is the report content ECIES-sealed by THIS client to one
    /// admin's public key — the server keeps only queue metadata (who
    /// reported whom, where); it cannot read a report. `blobs` is
    /// [{admin_id, blob}]; the server requires at least one and checks every
    /// target holds the admin role.
    public func fileReport(reportedID: String, threadID: String,
                           blobs: [[String: String]]) async -> ReportResult {
        guard let url = URL(string: "api/reports", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: [
                  "token": token, "reported_id": reportedID,
                  "thread_id": threadID, "blobs": blobs,
              ]) else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return .failed }
        if code == 200 { return .ok }
        return code == 429 ? .tooMany : .failed
    }

    /// Whether this space still owes its admin the first-run setup
    /// conversation (GET /api/me): we hold the admin role and setup_complete
    /// is not yet set — shell.js maybeStartSetup's gate, natively. False on
    /// any failure, so a flaky answer never conjures a setup conversation in
    /// a space that has long finished one.
    public func setupPending() async -> Bool {
        struct Resp: Codable { let role: String?; let setup_complete: Bool? }
        guard let me = try? await getJSON("/api/me", Resp.self) else { return false }
        return me.role == "admin" && me.setup_complete != true
    }

    /// The caller's pinned Away flag (GET /api/me) — what the settings toggle
    /// shows. nil when the fetch failed.
    public func away() async -> Bool? {
        struct Resp: Codable { let away: Bool? }
        return (try? await getJSON("/api/me", Resp.self))?.away
    }

    /// Pin (true) or unpin (false) your presence to Away — stored per user, so
    /// it follows you across devices; everyone's dots update via the broadcast.
    @discardableResult
    public func setAway(_ away: Bool) async -> Bool {
        await postJSON("api/presence", ["token": token, "away": away], requireSuccess: true)
    }

    /// The caller's DM door (GET /api/me): "" (or "everyone") = anyone in the
    /// space may start a DM with them; "nobody" = only admins and helper bots
    /// (issue #578). nil when the fetch failed or the server predates the
    /// setting — callers keep their picker gated, like the away toggle.
    public func dmPrivacy() async -> String? {
        struct Resp: Codable { let dm_privacy: String? }
        return (try? await getJSON("/api/me", Resp.self))?.dm_privacy
    }

    /// Set who may START a DM with you — "everyone" or "nobody" (POST
    /// /api/dm-privacy). Existing chats keep working; admins and bots always
    /// pass (the operator must stay reachable, Eleven's welcome DM is how
    /// onboarding speaks).
    @discardableResult
    public func setDMPrivacy(_ value: String) async -> Bool {
        await postJSON("api/dm-privacy", ["token": token, "dm_privacy": value], requireSuccess: true)
    }

    /// End a DM for BOTH parties (POST close-dm, issue #578): the server hides
    /// it on both sides and refuses new messages until someone reopens it.
    /// Strict about the status — endConversation reverts its optimistic close
    /// on anything but a real 200.
    public func closeDM(thread: String) async -> Bool {
        guard let url = URL(string: "api/threads/\(thread)/close-dm", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: ["token": token]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// reopenDM's outcome: .dmsClosed = the OTHER side's DM door is shut
    /// (403 {"error":"dms closed"}) — the one refusal with its own copy.
    public enum ReopenDM { case ok, dmsClosed, failed }

    /// Reopen an ended DM (POST reopen-dm) — for both parties, like ending it.
    public func reopenDM(thread: String) async -> ReopenDM {
        guard let url = URL(string: "api/threads/\(thread)/reopen-dm", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: ["token": token]) else { return .failed }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (body, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return .failed }
        if code == 200 { return .ok }
        struct R: Codable { let error: String? }
        let err = (try? JSONDecoder().decode(R.self, from: body))?.error ?? ""
        return err.contains("dms closed") ? .dmsClosed : .failed
    }

    /// Who I've blocked (GET /api/blocks, issue #578) — uids. Unlike mutes
    /// the record lives server-side (it's what ENFORCES no new contact:
    /// DMs, group adds, pushes). nil when the fetch failed — distinct from
    /// empty, so a network blip never reads as "blocked no one". Hand-rolled
    /// like nicknames(): an error body decodes as an all-nil Resp otherwise.
    public func blocks() async -> [String]? {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent("api/blocks"),
                                        resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        struct Resp: Codable { let blocked: [String]? }
        guard let url = comps.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return nil }
        return r.blocked ?? []
    }

    /// Block a person (POST /api/blocks): the server records no-new-contact
    /// both ways AND closes any existing DM (its dm_closed frame follows,
    /// like a manual close). Strict about the status — the profile card's
    /// inline "Couldn't save" hangs off a real refusal, not just a network
    /// error.
    public func block(uid: String) async -> Bool {
        guard let url = URL(string: "api/blocks", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: ["token": token, "user_id": uid]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Unblock (DELETE /api/blocks/{uid}). The DM stays closed (reopening is
    /// its own step through reopen-dm) and any mute stays put.
    public func unblock(uid: String) async -> Bool {
        guard let url = URL(string: "api/blocks/\(uid)", relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: ["token": token]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Remove a member from the space, optionally banning their key from ever
    /// re-registering (issue #578) — the same admin-gated endpoints the web
    /// Admin app's report queue uses. Bearer = this device's token; the
    /// server checks the member behind it holds the admin role.
    public func adminRemoveUser(uid: String, ban: Bool) async -> Bool {
        let escaped = uid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? uid
        guard let url = URL(string: "api/admin/users/\(escaped)/\(ban ? "ban" : "remove")",
                            relativeTo: baseURL) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await session.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Add a member to a thread: their copy of the thread key, wrapped to
    /// their public key (the server stores a blob it can't open).
    @discardableResult
    public func addMember(thread: String, userID: String, wrapped: String) async -> Bool {
        await postJSON("api/threads/\(thread)/members",
                       ["token": token, "user_id": userID, "wrapped": wrapped])
    }

    /// Rename a group: the encrypted {name} blob (thread key), like the web.
    @discardableResult
    public func setThreadName(thread: String, nameBlob: String) async -> Bool {
        await postJSON("api/threads/\(thread)/name",
                       ["token": token, "name_blob": nameBlob], requireSuccess: true)
    }

    public func leaveThread(thread: String) async -> Bool {
        await postJSON("api/threads/\(thread)/leave", ["token": token], requireSuccess: true)
    }

    public func setThreadAvatar(thread: String, blobID: String) async -> Bool {
        await postJSON("api/threads/\(thread)/avatar",
                       ["token": token, "blob_id": blobID], requireSuccess: true)
    }

    public func setThreadVisibility(thread: String, open: Bool, openKey: String?, openTier: String?) async -> Bool {
        var body: [String: Any] = ["token": token, "visibility": open ? "open" : "invite"]
        if open {
            if let openKey { body["open_key"] = openKey }
            if let openTier, !openTier.isEmpty { body["open_tier"] = openTier }
        }
        return await postJSON("api/threads/\(thread)/visibility", body, requireSuccess: true)
    }

    public func setThreadReplyTypes(thread: String, replyTypes: GroupReplyTypes) async -> Bool {
        await postJSON("api/threads/\(thread)/reply-types",
                       ["token": token, "reply_types": replyTypes.rawValue], requireSuccess: true)
    }

    public func setThreadDefaultJoin(thread: String, enabled: Bool) async -> Bool {
        await postJSON("api/threads/\(thread)/default",
                       ["token": token, "default": enabled], requireSuccess: true)
    }

    public func postDescription(blob: String) async -> Bool {
        await postJSON("api/description", ["token": token, "description_blob": blob], requireSuccess: true)
    }

    public func setTierShown(_ id: String, shown: Bool) async -> Bool {
        await postJSON("api/tiers/\(id)/show", ["token": token, "show": shown], requireSuccess: true)
    }

    @discardableResult
    private func postJSON(_ path: String, _ body: [String: Any], requireSuccess: Bool = false) async -> Bool {
        guard let url = URL(string: path, relativeTo: baseURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        let span = Perf.begin("api.post", slowMs: 1000)
        defer { span.end(path) }
        let resp = try? await session.data(for: req)
        guard let (_, response) = resp else { return false }
        if requireSuccess {
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        }
        return true
    }
}

/// Process-wide fetch-service state: LChatAPI is a value type constructed
/// freely all over (ThreadStore's computed property, ChatFeedModel's own
/// copy, the share extension), so the per-instance service URL learned from
/// FeatureGates — and the hashcash ticket earned against a service — live
/// here, keyed by instance host / service base respectively.
final class FetchService: @unchecked Sendable {
    static let shared = FetchService()
    private let lock = NSLock()
    private var urlByInstanceHost: [String: String] = [:]
    private var ticketByBase: [String: String] = [:]

    func url(forInstanceHost host: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return urlByInstanceHost[host] ?? ""
    }
    func setURL(_ url: String, forInstanceHost host: String) {
        lock.lock(); defer { lock.unlock() }
        urlByInstanceHost[host] = url
    }
    func ticket(for base: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return ticketByBase[base] ?? ""
    }
    func setTicket(_ ticket: String, for base: String) {
        lock.lock(); defer { lock.unlock() }
        ticketByBase[base] = ticket
    }
}
