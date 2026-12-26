import Foundation

// 🤖 What Admin's Apps and bots pages are drawn from, and what they change: what
// members can use and make, the bots, and the apps an admin has installed. The
// web's is adminappsbridge.js.

/// GET /api/admin/apps.
struct AdminInstalledApp: Decodable, Equatable, Identifiable {
    var name: String
    var version: Int?
    var size: Int64?
    var updated_at: Int64?
    var on_disk: Bool?
    var id: String { name }
}

/// What the space's bots last said they can use.
struct AdminModels: Decodable, Equatable {
    struct Model: Decodable, Equatable { var id: String, label: String? }
    var provider: String?
    var `default`: String?
    var models: [Model]?
}

/// What a bot is told.
struct AdminBotTold: Equatable {
    var what = ""
    var how = ""
    var knows = ""
    var model = ""
    var byName = false
    var listed = true

    init() {}
    init(_ got: [String: Any]) {
        func words(_ key: String) -> String { got[key] as? String ?? "" }
        (what, how, knows, model) = (words("description"), words("system_prompt"), words("docs"), words("model"))
        byName = words("listen") == "name" // "mention" is the same as none
        listed = got["available_to_members"] as? Bool ?? false
    }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: [String: Any] {
        ["description": Self.trimmed(what), "system_prompt": Self.trimmed(how), "docs": Self.trimmed(knows),
         "model": model, "listen": byName ? "name" : "", "available_to_members": listed]
    }
    /// Only what's different: another admin may have changed the rest.
    func changes(since was: AdminBotTold) -> [String: Any] {
        let before = was.body
        return body.filter { ($0.value as? NSObject) != (before[$0.key] as? NSObject) }
    }
}

/// A bot's page, kept as it was left while they look at something else.
struct AdminBotForm: Equatable {
    var told = AdminBotTold()
    var was = AdminBotTold()
    var changed: Bool { !told.changes(since: was).isEmpty }
}

/// A bot that's being added.
struct AdminNewBot: Equatable {
    var name = ""
    var told = AdminBotTold()
}

/// Everything here that's been read or half-written.
struct AdminAppState {
    var installed: [AdminInstalledApp]?
    var failed = false
    var turn = 0
    /// The one just installed, until its page has said so.
    var fresh = ""
    var bots: [String: AdminBotForm] = [:]
    var botFailed: Set<String> = []
    var newBot = AdminNewBot()
    /// A bot's link. The secret in it isn't kept anywhere else.
    var link: (bot: String, link: String)?
    var pasteName = ""
    var pasteCode = ""
}

extension AdminModel {
    /// Incoming webhooks have a page of their own.
    var bots: [AdminPerson] { people.filter { $0.isAgent && !$0.isHook } }
    func bot(_ id: String) -> AdminPerson? { bots.first { $0.id == id } }

    // MARK: what the space allows

    func setFeature(_ body: [String: Any], _ change: @escaping (inout AdminSpace.Settings) -> Void) async -> String {
        let said = await setUpdates(body, change)
        if said.isEmpty { await store.refresh() } // what's offered around the app follows
        return said
    }

    // MARK: installed apps

    func loadInstalled() async {
        guard let api else { apps.failed = true; return }
        struct Got: Decodable { let apps: [AdminInstalledApp]? }
        apps.turn += 1
        let mine = apps.turn
        let got = await api.adminRead("/api/admin/apps", Got.self).value
        guard mine == apps.turn else { return }
        apps.failed = got == nil
        if let got { apps.installed = got.apps ?? [] }
    }

    /// The line to say if it couldn't, or "" and it's there.
    func install(_ name: String, _ source: String) async -> String {
        guard AdminAppWords.valid(name) else { return AdminAppWords.badName }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return AdminAppWords.noCode }
        guard await api?.adminSend("/api/admin/apps/" + name, ["source": source], method: "PUT").outcome == .ok else { return AdminAppWords.notInstalled }
        apps.fresh = name
        await loadInstalled()
        return ""
    }

    func delete(_ app: AdminInstalledApp) async -> String {
        guard await api?.adminSend("/api/admin/apps/" + LChatAPI.piece(app.name), nil, method: "DELETE").outcome == .ok else { return AdminAppWords.notDeleted }
        apps.turn += 1
        apps.installed?.removeAll { $0.name == app.name }
        await loadInstalled()
        return ""
    }

    func source(of app: AdminInstalledApp) -> URL? { URL(string: store.instance.origin + "/static/apps-custom/\(LChatAPI.piece(app.name)).js") }

    // MARK: bots

    private func path(_ id: String) -> String { "/api/admin/bots/\(LChatAPI.piece(id))/config" }

    /// All of it, as the server has it: what this app doesn't know about goes
    /// back as it came.
    private func told(_ id: String) async -> [String: Any]? {
        await api?.adminJSON(path(id))
    }

    /// Reads what each is told, for the line under its name.
    func loadBots() async {
        await withTaskGroup(of: Void.self) { all in
            for b in bots { all.addTask { await self.loadBot(b.id) } }
        }
    }

    func loadBot(_ id: String) async {
        guard let got = await told(id) else { apps.botFailed.insert(id); return }
        apps.botFailed.remove(id)
        if let form = apps.bots[id], form.changed { return } // half-written
        let now = AdminBotTold(got)
        apps.bots[id] = AdminBotForm(told: now, was: now)
    }

    func saveBot(_ id: String) async -> String {
        guard let form = apps.bots[id] else { return AdminWords.failed }
        let some = form.told.changes(since: form.was)
        guard !some.isEmpty else { return AdminSpaceWords.saved }
        // The server takes the whole of it, and another admin may have changed
        // the rest since it was read.
        guard let now = await told(id), await api?.adminChange(path(id), now.merging(some) { _, new in new }) == .ok else { return AdminWords.failed }
        apps.bots[id]?.was = form.told
        await loadBot(id)
        return AdminSpaceWords.saved
    }

    /// Its id, or what to say.
    func addBot() async -> (id: String?, problem: String) {
        let name = apps.newBot.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return (nil, AdminAppWords.needName) }
        guard let id = await botLink(apps.newBot.told.body.merging(["label": name, "agent": true]) { _, new in new }) else { return (nil, AdminAppWords.addFailed) }
        apps.newBot = AdminNewBot()
        await load()
        return (id, "")
    }

    /// Another link for one that hasn't used its own.
    func newLink(for bot: AdminPerson) async -> String {
        if await botLink(["user_id": bot.id]) != nil { return "" }
        await load() // it may have joined since
        return AdminWords.failed
    }

    /// A bot gets a link, as a person would, and whatever uses it becomes the
    /// bot. The secret stays here: the server only has what it's checked against.
    private func botLink(_ body: [String: Any]) async -> String? {
        let t = InviteCrypto.randomSecret()
        guard let made = await Task.detached(priority: .userInitiated, operation: { try? InviteCrypto.derive(t) }).value else { return nil }
        struct Made: Decodable { let user_id: String }
        let r = await api?.adminSend("/api/admin/key-invites", body.merging(["id": made.id, "wrapped": "", "claim_hash": made.claimHash]) { _, new in new })
        guard r?.outcome == .ok, let id = r?.reply.flatMap({ try? JSONDecoder().decode(Made.self, from: $0) })?.user_id else { return nil }
        // The long form: it's what a bot has always been given (internal/client/invite.go).
        apps.link = (id, buildInviteLink(origin: store.instance.origin, shortLinks: false, t: t))
        return id
    }

    func remove(bot: AdminPerson) async -> String {
        guard await api?.removePerson(bot.id, ban: false, member: bot.joined) == .ok else { return AdminWords.failed }
        await left(bot)
        return ""
    }
}

extension LChatAPI {
    /// All of what's there, with what this app doesn't know about.
    func adminJSON(_ path: String) async -> [String: Any]? {
        guard let url = URL(string: path, relativeTo: baseURL) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
