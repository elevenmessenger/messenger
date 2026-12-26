import Foundation

// 🤖 The admin's list of everyone, as GET /api/admin/users gives it
// (internal/messenger/people.go). The chats' member list only has people you
// share a chat with. Names and photos are sealed under the space's key and
// opened only on this device.
public struct AdminPerson: Identifiable, Equatable {
    public let id: String
    /// The name shown here: this admin's own for them, or the one they chose.
    public var name = ""
    /// The one they chose.
    var label = ""
    var me = false
    var joined = false
    var joinedAt: Int64 = 0
    var createdAt: Int64 = 0
    public var isAdmin = false
    var isAgent = false
    /// Incoming webhooks post as one of these.
    var isHook = false
    var avatar: String?
    var publicKey = ""
    var invitedBy = ""
    var invitedByName = ""
    var joinedVia = ""
    var namedIn = 0
    var pendingDM = false
    var joinsAsAdmin = false
}

struct AdminUserRow: Decodable {
    let id: String
    var label: String?
    var created_at: Int64?
    var joined: Bool?
    var joined_at: Int64?
    var pending_dm: Bool?
    var is_agent: Bool?
    var kind: String?
    var role: String?
    var label_blob: String?
    var avatar: String?
    var public_key: String?
    var invited_by: String?
    var joined_via: String?
    var named_in: Int?
    var joins_as_admin: Bool?

    /// Opens the names and works out who invited whom. `known` is who the app
    /// can name already: a space older than #1871 sends no names here, nor photos
    /// or keys, so anyone not in it is "Someone" there.
    static func open(_ rows: [AdminUserRow], key: GroupKey?, nicknames: [String: NicknameEntry], known: [RosterEntry] = [], me: String) -> [AdminPerson] {
        let known = Dictionary(known.map { ($0.user_id, $0) }, uniquingKeysWith: { a, _ in a })
        var people = rows.map { r -> AdminPerson in
            var p = AdminPerson(id: r.id)
            let opened = (r.label_blob ?? "").isEmpty ? nil : try? key?.decryptString(blob: r.label_blob!)
            p.label = [opened, r.label, known[r.id]?.label].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            p.joined = r.joined ?? false
            p.name = Nicknames.displayName(nicknames[r.id], label: p.label)
            if p.name.isEmpty, p.joined { p.name = AdminWords.someone }
            p.me = r.id == me
            p.createdAt = r.created_at ?? 0
            p.joinedAt = r.joined_at ?? p.createdAt
            p.isAdmin = r.role == "admin"
            p.isAgent = r.is_agent ?? false
            p.isHook = r.kind == "webhook"
            p.avatar = r.avatar ?? known[r.id]?.avatar
            p.publicKey = r.public_key ?? known[r.id]?.public_key ?? ""
            p.invitedBy = r.invited_by ?? ""
            p.joinedVia = r.joined_via ?? ""
            p.namedIn = r.named_in ?? 0
            p.pendingDM = r.pending_dm ?? false
            p.joinsAsAdmin = r.joins_as_admin ?? false
            return p
        }
        let names = Dictionary(people.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        for i in people.indices where !people[i].invitedBy.isEmpty {
            let who = names[people[i].invitedBy] ?? ""
            people[i].invitedByName = who.isEmpty ? AdminWords.former : who
        }
        return people
    }
}

/// How a change went: done, refused with the server's own word for why, not
/// something it takes, or it never got there.
enum AdminOutcome: Equatable { case ok, refused(String), invalid, failed }

extension LChatAPI {
    /// A read only an admin gets. Nil when it couldn't be made, which is never
    /// the same as an empty list.
    func adminRead<T: Decodable>(_ path: String, _ type: T.Type) async -> (value: T?, forbidden: Bool) {
        guard let url = URL(string: path, relativeTo: baseURL) else { return (nil, false) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await session.data(for: req) else { return (nil, false) }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { return (nil, status == 401 || status == 403) }
        return (try? JSONDecoder().decode(T.self, from: data), false)
    }

    func adminChange(_ path: String, _ body: [String: Any]) async -> AdminOutcome { await adminSend(path, body).outcome }

    /// The same, with what came back.
    func adminSend(_ path: String, _ body: [String: Any]?, method: String = "POST") async -> (outcome: AdminOutcome, reply: Data?) {
        guard let data = try? JSONSerialization.data(withJSONObject: body ?? [:]) else { return (.failed, nil) }
        return await adminSend(path, data, "application/json", method)
    }

    /// A JPEG, as it is.
    func adminUpload(_ path: String, _ photo: Data) async -> AdminOutcome { await adminSend(path, photo, "image/jpeg", "POST").outcome }

    private func adminSend(_ path: String, _ data: Data, _ type: String, _ method: String) async -> (outcome: AdminOutcome, reply: Data?) {
        guard let url = URL(string: path, relativeTo: baseURL) else { return (.failed, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.httpBody = data
        guard let (reply, resp) = try? await session.data(for: req) else { return (.failed, nil) }
        switch (resp as? HTTPURLResponse)?.statusCode {
        case 200: return (.ok, reply)
        case 409:
            struct Why: Decodable { let error: String? }
            return (.refused((try? JSONDecoder().decode(Why.self, from: reply))?.error ?? ""), reply)
        case 400: return (.invalid, reply)
        default: return (.failed, reply)
        }
    }

    private func user(_ id: String, _ what: String) -> String {
        "/api/admin/users/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)/\(what)"
    }

    func setAdmin(_ id: String, _ admin: Bool) async -> AdminOutcome {
        await adminChange(user(id, "role"), ["role": admin ? "admin" : "member"])
    }

    /// `member` says whether this is about someone who has joined. The server
    /// refuses to delete a member who's taken for an unused invite (people.go).
    func removePerson(_ id: String, ban: Bool, member: Bool) async -> AdminOutcome {
        await adminChange(user(id, ban ? "ban" : "remove"), ["member": member])
    }
}
