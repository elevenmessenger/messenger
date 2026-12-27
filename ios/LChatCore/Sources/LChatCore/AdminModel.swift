import Foundation

// 🤖 What Admin's first page and People are drawn from: everyone here, the open
// reports, who's asking to join, and the access levels. One reading for all of
// them, so they can't disagree. The web's half is adminpage.js.
@MainActor
public final class AdminModel: ObservableObject {
    struct Asking: Decodable {
        let id: String
        var blob: String?
        var link_label: String?
        var created_at: Int64?
    }
    /// What an admin sees of someone asking to join: sealed to them alone.
    private struct Intro: Decodable { let name: String?, note: String? }

    public enum State: Equatable { case loading, ready, failed, gone }

    @Published public private(set) var state = State.loading
    @Published public private(set) var people: [AdminPerson] = []
    /// A space from before #1867 has no way to make someone an admin, or stop.
    /// Those send no keys with their list of people, and newer ones always do.
    private(set) var canChangeAdmins = true
    /// Every report, the open ones first and the newest of each before the rest.
    /// What's done about them is in AdminReports.swift.
    @Published var reports: [AdminReport] = []
    var open: [AdminReport] { reports.filter(\.isOpen) }
    var closing = AdminClosing()
    /// What's done about them, and about the links, is in AdminLinks.swift.
    @Published var asks: [AdminAsk] = []
    @Published var links: AdminLinks?
    @Published var linksFailed = false
    var linksTurn = 0
    var moved: [String: String] = [:]
    @Published var newLink = AdminNewLink()
    /// The space's name, photo and updates, and changing them: AdminSpace.swift.
    @Published var space: AdminSpace?
    @Published var spaceFailed = false
    @Published var draft = AdminSpaceDraft()
    @Published public internal(set) var photo = AdminPhoto.unread
    var photoShown = ""
    var spaceTurn = 0
    var savingSpace = false
    let branding: SpaceBranding?
    /// The bots and the installed apps: AdminApps.swift.
    @Published var apps = AdminAppState()
    /// The names of those asking, "" for one this admin can't open.
    public var asking: [String] { asks.map(\.name) }
    @Published var levels: [TierRow] = []
    /// What's being done to them: AdminLevels.swift.
    @Published var levelState = AdminLevelState()

    public let store: ThreadStore
    let api: LChatAPI?
    var turn = 0 // goes up with every reading, and every change

    init(store: ThreadStore, api: LChatAPI?) {
        self.store = store
        self.api = api
        branding = api.map { SpaceBranding(api: $0, userPriv: store.instance.userPriv) }
    }

    private static var latest: AdminModel?
    private static let all = NSHashTable<AdminModel>.weakObjects()
    /// The same one for each of Admin's pages, for as long as the space is open.
    /// On the Mac two spaces can be on screen at once.
    public static func shared(for store: ThreadStore) -> AdminModel {
        if let one = all.allObjects.first(where: { $0.store === store }) {
            latest = one
            return one
        }
        let made = AdminModel(store: store, api: store.instance.baseURL.map { LChatAPI(baseURL: $0, token: store.instance.deviceToken) })
        all.add(made)
        latest = made
        return made
    }

    /// How many reports and requests are waiting.
    public var waitingCount: Int { open.count + asking.count }
    var here: [AdminPerson] { people.filter { $0.joined && !$0.isAgent } }
    /// An invite whose link has run out can still be cancelled or sent again.
    var waiting: [AdminPerson] { people.filter { !$0.joined && !$0.isAgent } }
    var admins: Int { here.filter(\.isAdmin).count }
    public func person(_ id: String) -> AdminPerson? { people.first { $0.id == id } }
    func pays(_ id: String) -> Bool { levels.contains { $0.paid(by: id) } }
    func levels(of id: String) -> String { levels.filter { ($0.members ?? []).contains(id) }.compactMap(\.name).joined(separator: ", ") }

    func matching(_ search: String) -> [AdminPerson] {
        let q = search.trimmingCharacters(in: .whitespaces)
        // Their own name counts too, when the one shown is this admin's for them.
        return here.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) || $0.label.localizedCaseInsensitiveContains(q) }
            .sorted { $0.me != $1.me ? $0.me : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var reportsLine: String {
        AdminWords.about(open.map { (id: $0.reported_id, name: name(of: $0.reported_id)) })
    }
    /// Who's asking, when there are few enough to say and every name opens.
    var askingLine: String {
        asking.count < 4 && !asking.contains("") ? AdminWords.list(asking) : ""
    }

    /// Reads it all again. A reading that fails leaves what's there.
    public func load() async {
        guard let api else { state = .failed; return }
        // A space that hasn't been open yet: its names need its key.
        if store.roster.isEmpty { await store.refresh() }
        struct Users: Decodable { let users: [AdminUserRow] }
        struct Reports: Decodable { let reports: [AdminReport] }
        struct Requests: Decodable { let requests: [Asking] }
        struct Tiers: Decodable { let tiers: [TierRow]? }
        turn += 1
        let mine = turn
        async let everyone = api.adminRead("/api/admin/users", Users.self)
        async let filed = api.adminRead("/api/admin/reports", Reports.self)
        async let knocks = api.adminRead("/api/admin/join-requests", Requests.self)
        async let tiers = api.adminRead("/api/tiers?token=" + LChatAPI.piece(api.token), Tiers.self).value
        let (e, f, k, t) = await (everyone, filed, knocks, tiers)
        guard mine == turn else { return }
        if e.forbidden { state = .gone; return }
        guard let rows = e.value?.users, let filed = f.value?.reports, let requests = k.value?.requests else {
            if state != .ready { state = .failed }
            return
        }
        let key = store.instanceKey().flatMap { try? GroupKey(base64url: $0) }
        let names = store.nicknames, known = store.roster, me = store.myUserId, priv = store.instance.userPriv, pq = store.instance.userPqPriv
        // Hundreds of names to open, so not while the page is being drawn.
        // A report's words never change, so they're only opened once.
        let read = Dictionary(reports.map { ($0.id, $0.content) }, uniquingKeysWith: { a, _ in a }).compactMapValues { $0 }
        let opened = await Task.detached(priority: .userInitiated) {
            (AdminUserRow.open(rows, key: key, nicknames: names, known: known, me: me), requests.map { Self.open($0, priv: priv, pq: pq) },
             filed.map { $0.opened(read[$0.id], priv: priv, pq: pq) })
        }.value
        guard mine == turn else { return }
        canChangeAdmins = rows.contains { $0.public_key != nil }
        people = opened.0
        asks = opened.1
        reports = opened.2
        // The levels are only words beside a name, so losing them isn't a failure.
        if let t { levels = t.tiers ?? [] }
        state = .ready
    }

    nonisolated private static func open(_ q: Asking, priv: String, pq: String?) -> AdminAsk {
        let plain = (q.blob ?? "").isEmpty ? nil : try? ECIES.open(sealedB64: q.blob!, privPkcs8B64: priv, pqSeedB64: pq)
        let intro = plain.flatMap { try? JSONDecoder().decode(Intro.self, from: $0) }
        return AdminAsk(id: q.id, name: intro?.name ?? "", note: intro?.note ?? "", locked: intro == nil, via: q.link_label ?? "", createdAt: q.created_at ?? 0)
    }

    // MARK: changes
    //
    // Each hands back the line to say, "" when it worked. What worked is put
    // into the list at once, so a reading that fails afterwards can't show it
    // undone. A reading that set off before the change doesn't count.

    func setAdmin(_ p: AdminPerson, _ admin: Bool) async -> String {
        guard let api else { return AdminWords.failed }
        let r = await api.setAdmin(p.id, admin)
        guard r == .ok else { return Self.why(r, otherwise: AdminWords.failed) }
        turn += 1
        if let i = people.firstIndex(where: { $0.id == p.id }) { people[i].isAdmin = admin }
        if p.me && !admin { state = .gone }
        await store.refresh()
        await load()
        return ""
    }

    func remove(_ p: AdminPerson, ban: Bool) async -> String {
        guard let api, !p.me else { return AdminWords.removeFailed }
        let r = await api.removePerson(p.id, ban: ban, member: true)
        guard r == .ok else { return Self.why(r, otherwise: ban ? AdminWords.banFailed : AdminWords.removeFailed) }
        await left(p)
        return ""
    }

    func cancelInvite(_ p: AdminPerson) async -> String {
        guard let api, await api.removePerson(p.id, ban: false, member: false) == .ok else { return AdminWords.cancelFailed }
        await left(p)
        return ""
    }

    func left(_ p: AdminPerson) async {
        turn += 1
        people.removeAll { $0.id == p.id }
        // A chat with only them in it would be left with nobody's name on it.
        if let dm = dm(with: p) { store.setHidden(dm, true) }
        await store.refresh()
        await load()
    }

    private static func why(_ r: AdminOutcome, otherwise: String) -> String {
        switch r {
        case .refused("last admin"): AdminWords.last
        case .refused("not joined"): AdminWords.notJoinedYet
        default: otherwise
        }
    }

    // MARK: a chat, and a new link

    private func dm(with p: AdminPerson) -> ChatThread? {
        store.threads.first { $0.kind == "dm" && $0.members.contains(p.id) }
    }

    /// The chat with them, made on first use. They may share no chat with this
    /// admin, so they aren't in the member list: their key comes from here.
    func chat(with p: AdminPerson) async -> String? {
        if dm(with: p) != nil { return await store.openOrCreateDM(uid: p.id) }
        return await store.createChat(memberIDs: [p.id], groupName: nil, keys: p.publicKey.isEmpty ? [:] : [p.id: p.publicKey])
    }

    /// An invite into somebody else's chat can only be sent again from there.
    func canResend(_ p: AdminPerson) -> Bool { !p.pendingDM || dm(with: p) != nil }

    /// A new link for someone who hasn't used theirs. One into a chat of this
    /// admin's has to carry that chat's key, so it's sealed into the invite again.
    func resend(_ p: AdminPerson) async -> String? {
        guard canResend(p) else { return nil }
        return await mint(for: p)
    }

    /// An invite for somebody who'll be an admin when they join.
    func inviteAdmin() async -> String? {
        let link = await mint(for: nil)
        if link != nil { await load() }
        return link
    }

    /// For one person who has an invite already, or a new admin.
    private func mint(for p: AdminPerson?) async -> String? {
        guard let api else { return nil }
        let t = InviteCrypto.randomSecret()
        let made = await Task.detached(priority: .userInitiated) { try? InviteCrypto.derive(t) }.value
        guard let made else { return nil }
        // A sealed space's name opens with a key that rides in the link too.
        let b = await SealedBrandingResolver.linkKey(api: api, userPrivPkcs8B64: store.instance.userPriv)
        if let p, let dm = dm(with: p) {
            // The name they chose rides in the link they open, never this
            // admin's private one for them.
            var sealed = ["threadKey": dm.threadKeyB64]
            if !p.label.isEmpty { sealed["name"] = String(p.label.prefix(64)) }
            let from = store.instance.screenName.trimmingCharacters(in: .whitespaces)
            if !from.isEmpty { sealed["from"] = String(from.prefix(64)) }
            if !b.isEmpty { sealed["b"] = b }
            guard !dm.threadKeyB64.isEmpty, let wrapped = try? made.wrapKey.encryptJSON(sealed),
                  await api.adminChange("/api/invites", ["token": api.token, "id": made.id, "wrapped": wrapped, "thread_id": dm.id, "claim_hash": made.claimHash]) == .ok
            else { return nil }
            store.rememberInviteBindKey(uid: p.id, bindKey: made.bindKey)
            return buildInviteLink(origin: store.instance.origin, shortLinks: await api.shortLinksLive(), t: t, name: p.label, b: b, hintsSealed: true)
        }
        guard await api.adminChange("/api/admin/key-invites", ["label": "", "user_id": p?.id ?? "", "id": made.id, "wrapped": "", "claim_hash": made.claimHash, "agent": false, "grants_admin": p == nil]) == .ok
        else { return nil }
        return buildInviteLink(origin: store.instance.origin, shortLinks: await api.shortLinksLive(), t: t, b: b)
    }
}

public extension ThreadStore {
    /// Their profile photo, for someone this admin may share no chat with.
    func photo(of p: AdminPerson) -> AvatarSource? {
        guard let blob = p.avatar, !blob.isEmpty, let key = instanceKey(), let base = instance.baseURL else { return nil }
        return AvatarSource(blobID: blob, keyB64: key, baseURL: base, token: instance.deviceToken)
    }
}
