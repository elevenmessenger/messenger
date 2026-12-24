import Foundation

/// 🤖 Release notes, posted into Admin's Chat view: web/static/adminnotes.js on
/// this side. Admin's own page posts them when its settings open, so a phone
/// that goes to the Chat view first has to post them itself or it's empty.
/// Shared cases: test/event-vectors/admin.json.
public enum AdminNotes {
    struct Log: Equatable {
        var seen: [String] = []
        var skipped: [String] = []

        mutating func fold(_ e: Event) {
            switch e.type {
            case "admin.note":
                guard let id = e.id, !id.isEmpty else { return }
                if !seen.contains(id) { seen.append(id) }
                skipped.removeAll { $0 == id }
            case "admin.baseline":
                for id in e.ids ?? [] where !id.isEmpty && !seen.contains(id) {
                    seen.append(id)
                    skipped.append(id)
                }
            default: break
            }
        }
    }

    struct Event: Decodable {
        var type: String?
        var id: String?
        var ids: [String]?
    }

    /// The first run marks everything as seen and posts nothing. A note someone
    /// tapped, and any after it, always has to be there to read.
    static func toPost(_ ids: [String], _ log: Log, from: String) -> (baseline: [String], post: [String]) {
        let wanted = ids.firstIndex(of: from).map { ids[$0...] } ?? []
        if log.seen.isEmpty { return (ids.filter { !wanted.contains($0) }, Array(wanted)) }
        return ([], ids.filter { !log.seen.contains($0) || (wanted.contains($0) && log.skipped.contains($0)) })
    }

    /// format.js changelogParagraphs: no authorship marker, hard wraps undone.
    static func words(_ text: String) -> String {
        text.replacing(#/^\s*(?:🤖|👨|👤|🧑|👩)\s+/#, with: "")
            .split(separator: #/\n[ \t]*\n/#)
            .map { $0.replacing(#/[ \t]*\n[ \t]*/#, with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    @MainActor private static var last: Task<Void, Never>?

    /// Posts what's missing. One pass at a time, each reading the chat afresh,
    /// so two can't post the same note.
    @MainActor public static func bring(_ instance: SavedInstance, thread: ChatThread, myUserId: String, from: String = "") async {
        let before = last
        let pass = Task {
            await before?.value
            guard let base = instance.baseURL, let key = try? GroupKey(base64url: thread.threadKeyB64) else { return }
            await Pass(api: LChatAPI(baseURL: base, token: instance.deviceToken), key: key, thread: thread.id,
                       name: instance.screenName, uid: myUserId).run(from: from)
        }
        last = pass
        await pass.value
    }

    private struct Pass {
        let api: LChatAPI
        let key: GroupKey
        let thread: String
        let name: String
        let uid: String

        func run(from: String) async {
            // A chat that couldn't be read isn't an empty one.
            guard let entries = await api.changelog(), !entries.isEmpty, let log = await read() else { return }
            let todo = AdminNotes.toPost(entries.map(\.id), log, from: from)
            if !todo.baseline.isEmpty {
                guard await post(["type": "admin.baseline", "ids": todo.baseline]) else { return }
            }
            for e in entries where todo.post.contains(e.id) {
                let text = AdminNotes.words(e.text)
                guard !text.isEmpty else { continue }
                guard await post(["type": "admin.note", "id": e.id, "text": text]) else { return }
            }
        }

        private func read() async -> Log? {
            var rows: [ServerMessage] = []
            while true { // newest page first, back to the start
                guard let page = await api.logPage(thread: thread, before: rows.first?.id) else { return nil }
                rows.insert(contentsOf: page, at: 0)
                if page.count < LChatAPI.logPageSize { break }
            }
            var log = Log()
            for m in rows {
                if let e = try? key.decryptJSON(Event.self, blob: m.blob) { log.fold(e) }
            }
            return log
        }

        private func post(_ event: [String: Any]) async -> Bool {
            var obj = event
            obj["name"] = name
            obj["ts"] = Int64(Date().timeIntervalSince1970 * 1000)
            if !uid.isEmpty { obj["uid"] = uid }
            guard let data = try? JSONSerialization.data(withJSONObject: obj),
                  let blob = try? key.encryptData(data) else { return false }
            return await api.postMessage(thread: thread, blob: blob)
        }
    }
}

extension LChatAPI {
    struct ChangelogEntry: Decodable { let id: String; let text: String }

    /// The release notes this space was built with, oldest first. nil when it
    /// couldn't be asked.
    func changelog() async -> [ChangelogEntry]? {
        struct Resp: Decodable { let entries: [ChangelogEntry] }
        return try? await getJSON("/api/changelog", Resp.self).entries
    }

    static let logPageSize = 200

    /// One page of a chat's log, oldest first, or nil when it couldn't be read,
    /// which `messages` can't tell from an empty chat.
    func logPage(thread: String, before: Int64?) async -> [ServerMessage]? {
        struct Resp: Decodable {
            let messages: [ServerMessage]?
            let error: String?
        }
        var items = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "thread", value: thread),
                     URLQueryItem(name: "limit", value: String(Self.logPageSize))]
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        guard let r = try? await getJSON("/api/messages", Resp.self, query: items), r.error == nil else { return nil }
        return r.messages ?? []
    }
}
