import Foundation

// 🤖 Invites and links: who's asking to join, the join links, and who else can
// invite (docs/open-join-links.md). The web's half is joinlinksbridge.js and
// adminlinkspage.js. A join link can't open anything. Someone who uses one asks,
// or is let in, and the space's key reaches them from a member's device: this
// one, when it's this admin who lets them in.
struct AdminJoinLink: Decodable, Identifiable, Equatable {
    var id: String
    var label: String
    var joins = 0
    var max_joins = 0
    var expires_at = 0
    var approval = "manual"
    var paused = false
    var revoked = false
    /// Whoever uses it is in at once.
    var isOpen: Bool { approval == "auto" }

    private enum Keys: String, CodingKey { case id, label, joins, max_joins, expires_at, approval, paused, revoked_at }
    // The server leaves out what's empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        joins = try c.decodeIfPresent(Int.self, forKey: .joins) ?? 0
        max_joins = try c.decodeIfPresent(Int.self, forKey: .max_joins) ?? 0
        expires_at = try c.decodeIfPresent(Int.self, forKey: .expires_at) ?? 0
        approval = try c.decodeIfPresent(String.self, forKey: .approval) ?? "manual"
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        revoked = try c.decodeIfPresent(Int.self, forKey: .revoked_at) ?? 0 > 0
    }
}

/// Somebody asking to join. What they wrote is sealed to the admins there were.
struct AdminAsk: Identifiable, Equatable {
    let id: String
    var name = ""
    var note = ""
    var locked = false
    /// The link's own name.
    var via = ""
    var createdAt: Int64 = 0
    var who: String { name.isEmpty ? AdminWords.someone : name }
}

struct AdminLinks {
    struct Seats: Decodable { let paid: Int, used: Int }
    var links: [AdminJoinLink]
    /// Who came in by a link this week: the link, and them.
    var recent: [(link: String, person: String)]
    /// A link can let people straight in: there's a bot here to hand them the key.
    var canBeOpen: Bool
    var seats: Seats?
    var members: Bool
    /// Rides in each link of a space whose name is sealed.
    var brandingKey: String
}

/// A link that's being made, kept when they look at something else.
struct AdminNewLink: Equatable {
    var name = ""
    var isOpen = false
    var many = 0
    var stops = 0
}

/// What can be changed about a link.
enum AdminLinkChange {
    case open(Bool), many(Int), stops(Int), paused(Bool)

    var body: [String: Any] {
        switch self {
        case .open(let on): ["approval": on ? "auto" : "manual"]
        case .many(let n): ["max_joins": n]
        case .stops(let ts): ["expires_at": ts]
        case .paused(let on): ["paused": on]
        }
    }
    func made(to l: inout AdminJoinLink) {
        switch self {
        case .open(let on): l.approval = on ? "auto" : "manual"
        case .many(let n): l.max_joins = n
        case .stops(let ts): l.expires_at = ts
        case .paused(let on): l.paused = on
        }
    }
}

extension AdminModel {
    /// One given a new address is a new link, on the same page.
    func link(_ id: String) -> AdminJoinLink? {
        let now = moved[id] ?? id
        return links?.links.first { $0.id == now }
    }

    func url(of l: AdminJoinLink) -> String {
        let b = links?.brandingKey ?? ""
        return "\(store.instance.origin)/ask#l=\(l.id)" + (b.isEmpty ? "" : "~" + b)
    }

    func cameIn(by l: AdminJoinLink) -> [AdminPerson] {
        (links?.recent ?? []).filter { $0.link == l.id }.compactMap { person($0.person) }
    }

    /// The groups everyone starts in.
    var firstGroups: [String] { store.threads.filter { $0.kind == "group" && $0.defaultJoin == true }.map(\.title).filter { !$0.isEmpty } }

    /// Past the paid seats, an "anyone with the link" link asks an admin instead.
    var seatsNote: String? {
        guard let links, let seats = links.seats, seats.used >= seats.paid, links.links.contains(where: \.isOpen) else { return nil }
        return AdminLinkWords.seatsFull(seats.paid)
    }

    /// Reads them again. A reading that fails, or that set off before a change,
    /// leaves what's there.
    func loadLinks() async {
        guard let api else { linksFailed = true; return }
        struct Got: Decodable {
            struct Join: Decodable { let user_id: String, link_id: String }
            let links: [AdminJoinLink]?
            let recent: [Join]?
            let auto_blocked: String?
            let seats: AdminLinks.Seats?
        }
        struct Settings: Decodable { let user_invites: Bool }
        linksTurn += 1
        let mine = linksTurn
        async let read = api.adminRead("/api/admin/join-links", Got.self).value
        async let settings = api.adminRead("/api/admin/settings", Settings.self).value
        async let key = SealedBrandingResolver.linkKey(api: api, userPrivPkcs8B64: store.instance.userPriv)
        let (got, may, b) = await (read, settings, key)
        guard mine == linksTurn else { return }
        guard let got, let may else { linksFailed = true; return }
        linksFailed = false
        links = AdminLinks(links: (got.links ?? []).filter { !$0.revoked }, recent: (got.recent ?? []).map { ($0.link_id, $0.user_id) },
                           canBeOpen: (got.auto_blocked ?? "").isEmpty, seats: got.seats, members: may.user_invites, brandingKey: b)
    }

    // MARK: asking to join

    /// Lets them in, or not. "" when it worked.
    func decide(_ q: AdminAsk, letIn: Bool) async -> String {
        let failed = letIn ? AdminLinkWords.approveFailed : AdminLinkWords.declineFailed
        guard let api else { return failed }
        let (outcome, reply) = await api.adminSend("/api/admin/join-requests/\(LChatAPI.piece(q.id))/\(letIn ? "approve" : "decline")", nil)
        guard outcome == .ok else {
            await load() // another admin may have answered first
            return asks.contains { $0.id == q.id } ? failed : ""
        }
        if letIn { await handKey(reply) }
        turn += 1
        asks.removeAll { $0.id == q.id }
        await load()
        return ""
    }

    /// They may share no chat with anyone yet, and other devices only give the
    /// key to people theirs knows. So this admin's does, at once: they've just
    /// said who may have it, and the space says which key is that person's, as it
    /// does for everybody. If it's missed, their own app asks for it again.
    private func handKey(_ reply: Data?) async {
        struct In: Decodable { let user_id: String, public_key: String }
        guard let api, let reply, let them = try? JSONDecoder().decode(In.self, from: reply), !them.public_key.isEmpty,
              let raw = store.instanceKey().flatMap({ Data(base64urlEncoded: $0) }) else { return }
        let wrapped = await Task.detached(priority: .userInitiated) { try? ECIES.wrap(rawKey: raw, recipientPubB64: them.public_key) }.value
        if let wrapped { await api.grantInstanceKey([["user_id": them.user_id, "wrapped": wrapped]]) }
    }

    // MARK: changes
    //
    // Shown at once and put back if it fails. Then it's read again, and if that
    // fails, the change is still what's shown.

    func setMembersInvite(_ on: Bool) async -> String {
        guard let api, let was = links?.members else { return AdminWords.failed }
        linksTurn += 1
        links?.members = on
        let ok = await api.adminChange("/api/admin/settings", ["user_invites": on]) == .ok
        linksTurn += 1
        if !ok { links?.members = was }
        await loadLinks()
        return !ok ? AdminWords.failed : on ? AdminLinkWords.membersOn : AdminLinkWords.membersOff
    }

    func change(_ l: AdminJoinLink, _ what: AdminLinkChange) async -> String {
        guard let api else { return AdminWords.failed }
        func put(_ edit: (inout AdminJoinLink) -> Void) {
            linksTurn += 1
            if let i = links?.links.firstIndex(where: { $0.id == l.id }), links != nil { edit(&links!.links[i]) }
        }
        put { what.made(to: &$0) }
        let r = await api.adminChange("/api/admin/join-links/\(LChatAPI.piece(l.id))", what.body)
        // Only this was being changed, so it's the whole link that goes back.
        put { if r != .ok { $0 = l } }
        await loadLinks()
        return r == .ok ? "" : r == .refused("no_bot") ? AdminLinkWords.noBot : AdminWords.failed
    }

    /// A new address in place of the old one, which stops working.
    func newAddress(_ l: AdminJoinLink) async -> String {
        guard let api else { return AdminLinkWords.addressFailed }
        let (outcome, reply) = await api.adminSend("/api/admin/join-links/\(LChatAPI.piece(l.id))/rotate", nil)
        guard outcome == .ok, let new = Self.id(in: reply) else { return AdminLinkWords.addressFailed }
        linksTurn += 1
        for (old, now) in moved where now == l.id { moved[old] = new }
        moved[l.id] = new
        if let i = links?.links.firstIndex(where: { $0.id == l.id }) { links?.links[i].id = new }
        await loadLinks()
        return ""
    }

    func delete(_ l: AdminJoinLink) async -> String {
        guard let api, await api.adminSend("/api/admin/join-links/\(LChatAPI.piece(l.id))/revoke", nil).outcome == .ok else { return AdminLinkWords.deleteFailed }
        linksTurn += 1
        links?.links.removeAll { $0.id == l.id }
        await loadLinks()
        return ""
    }

    /// The new link's id, or what to say.
    func makeLink() async -> (id: String?, problem: String) {
        let label = newLink.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return (nil, AdminLinkWords.needName) }
        guard let api else { return (nil, AdminLinkWords.createFailed) }
        let (outcome, reply) = await api.adminSend("/api/admin/join-links", [
            "label": label, "approval": newLink.isOpen && links?.canBeOpen == true ? "auto" : "manual", "max_joins": newLink.many, "expires_at": newLink.stops,
        ])
        guard outcome == .ok, let id = Self.id(in: reply) else { return (nil, AdminLinkWords.createFailed) }
        newLink = AdminNewLink()
        linksTurn += 1
        await loadLinks()
        return (id, "")
    }

    private static func id(in reply: Data?) -> String? {
        struct Made: Decodable { let id: String }
        return reply.flatMap { try? JSONDecoder().decode(Made.self, from: $0) }?.id
    }

    /// Names are kept to what the space takes.
    static func cut(_ name: String) -> String {
        var s = name
        while s.unicodeScalars.count > 80 { s.removeLast() }
        return s
    }
}
