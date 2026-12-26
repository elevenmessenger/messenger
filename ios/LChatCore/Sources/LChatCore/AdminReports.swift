import Foundation

// 🤖 Reports, and what an admin does about one. The web's half is
// peoplebridge.js and adminreportspage.js. What was sent is sealed to each
// admin's own key, and opened only on this device.
struct AdminReport: Decodable, Identifiable, Equatable {
    struct Content: Decodable, Equatable {
        struct Message: Decodable, Equatable {
            var name: String?
            var text: String?
            var attachments: [String]?
        }
        var category: String?
        var text: String?
        var evidence: [Message]?
    }
    let id: String
    var created_at: Int64 = 0
    var reporter_id = ""
    let reported_id: String
    var thread_id = ""
    var status: String
    var action = ""
    var resolved_by = ""
    var resolved_at: Int64 = 0
    var reporter_count = 0
    var reported_count = 0
    var invited_by = ""
    private var blob = ""
    /// Nil when it wasn't sealed to this admin, or can't be opened.
    var content: Content?

    var isOpen: Bool { status == "open" }

    private enum Keys: String, CodingKey {
        case id, created_at, reporter_id, reported_id, thread_id, status, action, resolved_by, resolved_at, reporter_count, reported_count, invited_by, blob
    }
    // The server leaves out what's empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        reported_id = try c.decode(String.self, forKey: .reported_id)
        status = try c.decode(String.self, forKey: .status)
        func text(_ k: Keys) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? "" }
        func number(_ k: Keys) -> Int64 { (try? c.decodeIfPresent(Int64.self, forKey: k)) ?? 0 }
        (created_at, resolved_at) = (number(.created_at), number(.resolved_at))
        (reporter_count, reported_count) = (Int(number(.reporter_count)), Int(number(.reported_count)))
        (reporter_id, thread_id, action) = (text(.reporter_id), text(.thread_id), text(.action))
        (resolved_by, invited_by, blob) = (text(.resolved_by), text(.invited_by), text(.blob))
    }

    func opened(_ known: Content?, priv: String, pq: String?) -> AdminReport {
        var r = self
        r.blob = ""
        r.content = known
        if known == nil, !blob.isEmpty, let plain = try? ECIES.open(sealedB64: blob, privPkcs8B64: priv, pqSeedB64: pq) {
            r.content = try? JSONDecoder().decode(Content.self, from: plain)
        }
        return r
    }
}

/// One line of what admins have done (GET /api/admin/audit).
struct AdminDeed: Decodable, Identifiable, Equatable {
    let id: Int64
    let ts: Int64
    let actor_id: String
    let action: String
    var subject_id: String?
    var detail: String?
}

/// What closing a report has got to, for the ones still open. Doing something
/// about a report and closing it are two requests, so the first can work and the
/// second fail.
struct AdminClosing {
    /// What's been done about each, in order: `to` is which level, as there can
    /// be more. The person may have gone, and the button with them.
    var did: [String: [(action: String, to: String)]] = [:]
    /// A half-written warning, for as long as the space is open.
    var drafts: [String: String] = [:]
}

/// A warning on its way: the chat it's in, the sealed message, and how far it
/// has got. Once it has gone it's never sent again (the web's warnonce.js).
struct AdminWarning {
    let person: String
    let thread: String
    let blob: String
    var sent = false
    var recorded = false
    /// By space and report. Kept while the app runs, whichever space is open.
    @MainActor static var going: [String: AdminWarning] = [:]
}

@MainActor
extension AdminModel {
    // MARK: what a report's page says

    func report(_ id: String) -> AdminReport? { reports.first { $0.id == id } }
    var closed: [AdminReport] { reports.filter { !$0.isOpen }.sorted { $0.resolved_at > $1.resolved_at } }
    func name(of id: String, gone: String = AdminWords.formerMember) -> String { person(id)?.name ?? gone }

    func title(_ r: AdminReport) -> String { AdminReportWords.title(name(of: r.reported_id), r.content?.category) }
    func fromLine(_ r: AdminReport) -> String {
        AdminReportWords.from(name(of: r.reporter_id), group: group(r)?.title ?? "", r.created_at)
    }
    func closedLine(_ r: AdminReport) -> String {
        AdminReportWords.closedLine(by: name(of: r.resolved_by, gone: AdminReportWords.anAdmin), r.action)
    }
    func deedLine(_ e: AdminDeed) -> String {
        let who = e.actor_id == "console" ? AdminReportWords.console : name(of: e.actor_id, gone: AdminReportWords.formerAdmin)
        let whom = e.subject_id ?? ""
        if e.action == "join.auto" {
            return AdminReportWords.deed(e, by: whom.isEmpty ? AdminReportWords.someMember : name(of: whom), to: "")
        }
        return AdminReportWords.deed(e, by: who, to: whom.isEmpty ? "" : name(of: whom, gone: AdminWords.former))
    }

    /// The chat it's about, when it's a group this admin is in too: only someone
    /// in a group can take somebody else out of it.
    func group(_ r: AdminReport) -> ChatThread? {
        r.thread_id.isEmpty ? nil : store.threads.first { $0.id == r.thread_id && $0.kind == "group" }
    }
    func groupToLeave(_ r: AdminReport) -> ChatThread? {
        guard let g = group(r), g.members.contains(r.reported_id), !isDone(r, "removed_thread") else { return nil }
        return g
    }
    func levelsHeld(by id: String) -> [(id: String, name: String)] {
        person(id) == nil ? [] : levels.filter { ($0.members ?? []).contains(id) }.map { ($0.id, $0.name ?? "") }
    }

    func audit(before: Int64) async -> [AdminDeed]? {
        struct Page: Decodable { let entries: [AdminDeed] }
        return await api?.adminRead("/api/admin/audit" + (before > 0 ? "?before=\(before)" : ""), Page.self).value?.entries
    }

    // MARK: doing something about it
    //
    // Each hands back the line to say, "" when the report is closed.

    private func isDone(_ r: AdminReport, _ action: String, to: String = "") -> Bool {
        closing.did[r.id]?.contains { $0.action == action && $0.to == to } ?? false
    }

    func closeWithNothing(_ r: AdminReport) async -> String { await settle(r, "dismissed") }

    func removeFromGroup(_ r: AdminReport) async -> String {
        await settle(r, "removed_thread") {
            guard let api = self.api, await api.adminChange("/api/threads/\(LChatAPI.piece(r.thread_id))/remove", ["token": api.token, "user_id": r.reported_id]) == .ok
            else { return AdminReportWords.failed }
            await self.store.refresh()
            return ""
        }
    }

    func removeLevel(_ level: String, _ r: AdminReport) async -> String {
        await settle(r, "demoted", to: level) {
            guard let api = self.api, await api.adminChange("/api/tiers/\(LChatAPI.piece(level))/remove", ["token": api.token, "user_id": r.reported_id]) == .ok
            else { return AdminReportWords.failed }
            return ""
        }
    }

    func removePerson(_ r: AdminReport, ban: Bool) async -> String {
        await settle(r, ban ? "banned" : "removed_space") {
            guard let p = self.person(r.reported_id) else { return AdminReportWords.failed }
            let said = await self.remove(p, ban: ban)
            return said.isEmpty || said == AdminWords.last ? said : AdminReportWords.failed
        }
    }

    func warn(_ r: AdminReport, _ words: String) async -> String {
        await settle(r, "warned") {
            await self.sendWarning(r, words.trimmingCharacters(in: .whitespacesAndNewlines)) ? "" : AdminReportWords.failed
        }
    }

    /// Does the thing, then closes the report as that. Pressing again after
    /// closing it failed doesn't do the thing twice. Without one, it's closed as
    /// whatever was done before.
    private func settle(_ r: AdminReport, _ action: String, to: String = "", _ deed: (() async -> String)? = nil) async -> String {
        guard let api else { return AdminReportWords.failed }
        var action = action
        if let deed {
            if !isDone(r, action, to: to) {
                let problem = await deed()
                guard problem.isEmpty else { return problem }
                closing.did[r.id, default: []].append((action, to))
            }
        } else if let last = closing.did[r.id]?.last {
            action = last.action
        } else if let w = AdminWarning.going[warningKey(r)], w.sent {
            // It went, though it couldn't be written down. One more try.
            action = "warned"
            _ = await record(r, w)
        }
        guard await api.adminChange("/api/admin/reports/\(LChatAPI.piece(r.id))/resolve", ["action": action]) == .ok else {
            await load()
            // Another admin may have closed it first. If it's still open, it failed.
            return report(r.id)?.isOpen == true ? AdminReportWords.failed : ""
        }
        // It is closed, even if nothing can be read again just now.
        turn += 1
        closing.did[r.id] = nil
        closing.drafts[r.id] = nil
        AdminWarning.going[warningKey(r)] = nil
        if let i = reports.firstIndex(where: { $0.id == r.id }) {
            reports[i].status = "resolved"
            reports[i].action = action
            reports[i].resolved_by = store.myUserId
            reports[i].resolved_at = Int64(Date.now.timeIntervalSince1970)
        }
        await load()
        return ""
    }

    // MARK: a warning

    private func warningKey(_ r: AdminReport) -> String { store.instance.id + " " + r.id }

    /// True once it has gone and been written down. The words are an ordinary
    /// encrypted message from this admin, with the flag inside: the server only
    /// learns that a warning was given.
    private func sendWarning(_ r: AdminReport, _ words: String) async -> Bool {
        guard let api, let p = person(r.reported_id), !words.isEmpty else { return false }
        let key = warningKey(r)
        if let w = AdminWarning.going[key], !w.sent {
            // No answer came the last time. The chat says whether it went.
            guard let there = await api.has(w.blob, in: w.thread) else { return false }
            if there { AdminWarning.going[key]?.sent = true } else { AdminWarning.going[key] = nil }
        }
        if AdminWarning.going[key] == nil {
            guard let id = await chat(with: p), let chat = store.threads.first(where: { $0.id == id }),
                  let group = try? GroupKey(base64url: chat.threadKeyB64) else { return false }
            let message = MessagePayload(uid: store.myUserId, name: store.instance.screenName, text: words,
                                         ts: Int64(Date.now.timeIntervalSince1970 * 1000), warn: true)
            guard let blob = try? group.encryptJSON(message) else { return false }
            AdminWarning.going[key] = AdminWarning(person: p.id, thread: id, blob: blob)
            switch await api.post(blob, to: id) {
            case true?: AdminWarning.going[key]?.sent = true
            case false?: AdminWarning.going[key] = nil; return false
            case nil: return false
            }
        }
        guard let w = AdminWarning.going[key] else { return false }
        return await record(r, w)
    }

    private func record(_ r: AdminReport, _ w: AdminWarning) async -> Bool {
        if w.recorded { return true }
        guard await api?.adminChange("/api/admin/warn", ["user_id": w.person, "report_id": r.id]) == .ok else { return false }
        AdminWarning.going[warningKey(r)]?.recorded = true
        return true
    }
}

extension LChatAPI {
    static func piece(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_."))) ?? s
    }

    /// True once it's stored, false when it certainly isn't, nil when no answer
    /// came back.
    func post(_ blob: String, to thread: String) async -> Bool? {
        guard let url = URL(string: "/api/messages?token=" + Self.piece(token), relativeTo: baseURL),
              let body = try? JSONSerialization.data(withJSONObject: ["thread_id": thread, "blob": blob]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (_, resp) = try? await session.data(for: req), let status = (resp as? HTTPURLResponse)?.statusCode, status < 500 else { return nil }
        return status == 200
    }

    /// Whether that very message is in the chat. Nil when it couldn't be read.
    func has(_ blob: String, in thread: String) async -> Bool? {
        struct Page: Decodable { struct Row: Decodable { let blob: String }; let messages: [Row] }
        return await adminRead("/api/messages?limit=200&token=\(Self.piece(token))&thread=\(Self.piece(thread))", Page.self).value?.messages.contains { $0.blob == blob }
    }
}
