import Foundation

// 🤖 What Admin's Access levels pages are drawn from, and what they change. A
// level has a key of its own, made and handed out on the devices of people who
// hold it. The server only has copies it can't open. The web's is
// adminlevelsbridge.js.

/// GET /api/admin/billing: how the space takes payments.
struct AdminPay: Decodable, Equatable {
    /// Whether this server can take payments at all.
    var platform: Bool?
    /// Whether this space has a Stripe account.
    var available: Bool?
    var account_id: String?
}

/// What's written on a level's price page, kept until it's saved.
struct AdminPrice: Equatable {
    var amount = ""
    var currency = "eur"
    var interval = "month"

    init() {}
    init(_ l: TierRow) {
        amount = AdminLevelWords.amount(of: l.price_cents ?? 0)
        if let c = l.currency, !c.isEmpty { currency = c.lowercased() }
        if let i = l.interval, !i.isEmpty { interval = i }
    }
}

struct AdminLevelState {
    var pay: AdminPay?
    /// The server has said it was never set up for Stripe.
    var noStripe = false
    var failed = false
    var turn = 0
    var newName = ""
    var prices: [String: AdminPrice] = [:]
    /// Who has been put in or taken out and not heard back about.
    var wanted: [String: Bool] = [:]
    /// One change at a time: the first person in a new level is who its key is
    /// made for, and it's only made once.
    var last: Task<Bool, Never>?
}

extension AdminModel {
    func level(_ id: String) -> TierRow? { levels.first { $0.id == id } }
    /// Members who haven't been given the level's key yet.
    func late(_ l: TierRow) -> Set<String> { Set(l.members ?? []).subtracting(l.have ?? []) }

    private func tier(_ id: String, _ what: String) -> String { "/api/tiers/\(LChatAPI.piece(id))/\(what)" }
    private func body(_ more: [String: Any] = [:]) -> [String: Any] { more.merging(["token": api?.token ?? ""]) { a, _ in a } }

    /// Reads them again. A reading that fails leaves what's there.
    func loadLevels() async {
        guard let api else { levelState.failed = true; return }
        struct Tiers: Decodable { let tiers: [TierRow]? }
        levelState.turn += 1
        let mine = levelState.turn
        let token = "?token=" + LChatAPI.piece(api.token)
        async let rows = api.adminRead("/api/tiers" + token, Tiers.self).value
        async let pay = api.adminRead("/api/admin/billing" + token, AdminPay.self).value
        let (r, p) = await (rows, pay)
        guard mine == levelState.turn else { return }
        guard let r, let p else { levelState.failed = true; return }
        levelState.failed = false
        levelState.pay = p
        levels = r.tiers ?? []
        guard p.platform == true, p.available != true else { return }
        // What the web asks before it offers the trip. No answer isn't a no.
        struct Way: Decodable { let client_id: String? }
        if let way = await api.adminRead("/api/oauth/config" + token + "&service=stripe", Way.self).value { levelState.noStripe = (way.client_id ?? "").isEmpty }
    }

    /// Everything a change to a level shows up in.
    private func levelChanged() async {
        await store.refresh()
        await loadLevels()
    }

    /// Its id, or what to say.
    func makeLevel() async -> (id: String?, problem: String) {
        let name = levelState.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return (nil, AdminLevelWords.needName) }
        struct Made: Decodable { let id: String }
        let r = await api?.adminSend("/api/tiers", body(["name": name]))
        guard r?.outcome == .ok, let id = r?.reply.flatMap({ try? JSONDecoder().decode(Made.self, from: $0) })?.id, !id.isEmpty else { return (nil, AdminLevelWords.newFailed) }
        levelState.newName = ""
        await levelChanged()
        return (id, "")
    }

    func deleteLevel(_ l: TierRow) async -> String {
        switch await api?.adminSend("/api/tiers/" + LChatAPI.piece(l.id), body(), method: "DELETE").outcome {
        case .ok: break
        case .refused: return AdminLevelWords.deleteNo
        default: return AdminWords.failed
        }
        levelState.turn += 1
        levels.removeAll { $0.id == l.id }
        await levelChanged()
        return ""
    }

    func setSeen(_ l: TierRow, by policy: String) async -> String {
        guard await api?.adminChange(tier(l.id, "policy"), body(["policy": policy])) == .ok else { return AdminWords.failed }
        levelState.turn += 1
        if let i = levels.firstIndex(where: { $0.id == l.id }) { levels[i].visibility = policy }
        await loadLevels()
        return ""
    }

    // MARK: who's in it

    /// Everyone who can be in one. A bot never is: that would widen what it can
    /// read, and is decided one chat at a time (docs/bots.md).
    func isIn(_ p: AdminPerson, _ l: TierRow) -> Bool { levelState.wanted[l.id + " " + p.id] ?? (l.members ?? []).contains(p.id) }

    /// Puts one person in a level or takes them out.
    func put(_ p: AdminPerson, in l: TierRow, _ into: Bool) async -> String {
        let key = l.id + " " + p.id, before = levelState.last
        levelState.wanted[key] = into // as pressed, so that a refusal is drawn as a change back
        let turn = Task { () -> Bool in
            _ = await before?.value
            guard await api?.adminChange(tier(l.id, into ? "members" : "remove"), body(["user_id": p.id])) == .ok else { return false }
            if into { await giveKeys(l.id) } // or somebody else who holds it gives it to them later
            await levelChanged()
            return true
        }
        levelState.last = turn
        let ok = await turn.value
        if levelState.wanted[key] == into { levelState.wanted[key] = nil }
        return ok ? "" : AdminWords.failed
    }

    /// Makes sure everyone in a level has its key, as far as this device can: our
    /// copy, or a new one when nobody has ever had one. An admin who isn't in the
    /// level doesn't keep what they made: looking after a level isn't a way to
    /// read what's kept to it (billingui.js ensureTierKeys).
    private func giveKeys(_ id: String) async {
        await loadLevels()
        guard let api, let l = level(id), l.key_lost != true else { return }
        let need = late(l)
        guard !need.isEmpty else { return }
        let keys = need.sorted().compactMap { uid in person(uid).flatMap { $0.publicKey.isEmpty ? nil : (uid, $0.publicKey) } }
        let priv = store.instance.userPriv, ours = l.wrapped ?? "", held = !(l.have ?? []).isEmpty
        let grants = await Task.detached(priority: .userInitiated) { () -> [[String: String]] in
            let raw: Data
            if let mine = ours.isEmpty ? nil : try? ECIES.unwrap(wrappedB64: ours, privPkcs8B64: priv) { raw = mine }
            else if held { return [] } // whoever has it is asked by the server
            else { raw = ECIES.randomAESKey() }
            return keys.compactMap { uid, pub in (try? ECIES.wrap(rawKey: raw, recipientPubB64: pub)).map { ["user_id": uid, "wrapped": $0] } }
        }.value
        guard !grants.isEmpty else { return } // a key that reached nobody must not be the level's
        // Refused, somebody else made it first: theirs is the level's.
        _ = await api.adminChange(tier(id, "keys"), body(["grants": grants]))
    }

    // MARK: what it costs

    func savePrice(_ l: TierRow) async -> String {
        guard let p = levelState.prices[l.id] else { return AdminLevelWords.priceFailed }
        let cents = AdminLevelWords.cents(in: p.amount)
        guard cents > 0 else { return AdminLevelWords.badAmount }
        guard await setPrice(l, ["cents": cents, "currency": p.currency, "interval": p.interval]) else { return AdminLevelWords.priceFailed }
        return AdminSpaceWords.saved
    }

    func stopSelling(_ l: TierRow) async -> String {
        guard await setPrice(l, ["cents": 0]) else { return AdminWords.failed }
        return AdminSpaceWords.saved
    }

    private func setPrice(_ l: TierRow, _ price: [String: Any]) async -> Bool {
        guard await api?.adminChange(tier(l.id, "price"), body(price)) == .ok else { return false }
        levelState.prices[l.id] = nil // it's the level's own now
        await loadLevels()
        return true
    }
}
