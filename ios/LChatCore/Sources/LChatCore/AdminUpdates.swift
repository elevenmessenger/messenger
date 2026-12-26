import Foundation

/// 🤖 Writing the lines in Admin's chat for a report or somebody asking to join
/// (the web's are adminway.js writeLine and askLine). The space only says that
/// it has happened, so whichever of an admin's devices is in use writes it down.
/// A browser does it at once; these wait to see whether one has.
@MainActor
public final class AdminUpdates {
    public static let shared = AdminUpdates()

    /// The iPhone gives the Mac time too.
    #if os(macOS)
    var wait: Duration = .seconds(6)
    #else
    var wait: Duration = .seconds(8)
    #endif
    var inUse: () -> Bool = { ChatSocket.appIsActive() }

    private struct Space {
        var reports = 0
        var asked = false
        /// Written by this device, or by another while this one waited.
        var written: Set<String> = []
        var writing: Task<Void, Never>?
    }
    private var spaces: [String: Space] = [:]
    private let session: URLSession

    init(session: URLSession = LChatAPI.sharedSession) { self.session = session }

    /// Every frame a space sends, from the app's one connection to it.
    public func heard(_ frame: ChatSocket.Frame, in store: ThreadStore) {
        let id = store.instance.id
        switch frame.type {
        case "msg":
            guard spaces[id]?.writing != nil, let thread = Self.chat(store), frame.thread_id == thread.id,
                  let blob = frame.blob, let type = Self.type(of: blob, thread) else { return }
            spaces[id]?.written.insert(type)
        case "report_notice":
            spaces[id, default: Space()].reports = max(1, frame.n ?? 1)
            start(store)
        case "join_requested":
            spaces[id, default: Space()].asked = true
            start(store)
        default: break
        }
    }

    private func start(_ store: ThreadStore) {
        let id = store.instance.id
        guard store.isAdmin, inUse(), spaces[id]?.writing == nil else {
            // One that's already waiting writes this down too.
            if spaces[id]?.writing == nil { spaces[id] = nil }
            return
        }
        spaces[id]?.writing = Task {
            try? await Task.sleep(for: wait)
            let now = spaces.removeValue(forKey: id) ?? Space()
            guard inUse(), let thread = Self.chat(store) else { return }
            if now.reports > 0, !now.written.contains("admin.report") {
                await write("admin.report", now.reports, thread, store)
            }
            // The last line about requests already says so, until it's read.
            if now.asked, !now.written.contains("admin.ask"), await !unreadAsk(thread, store), let n = await asking(store), n > 0 {
                await write("admin.ask", n, thread, store)
            }
        }
    }

    /// For tests: until everything heard so far has been dealt with.
    func settled(_ store: ThreadStore) async { await spaces[store.instance.id]?.writing?.value }

    private func write(_ type: String, _ n: Int, _ thread: ChatThread, _ store: ThreadStore) async {
        guard let api = api(store), let key = try? GroupKey(base64url: thread.threadKeyB64),
              let data = try? JSONSerialization.data(withJSONObject: [
                  "type": type, "n": n, "name": store.instance.screenName, "uid": store.myUserId,
                  "ts": Int64(Date().timeIntervalSince1970 * 1000)] as [String: Any]),
              let blob = try? key.encryptData(data) else { return }
        _ = await api.postMessage(thread: thread.id, blob: blob)
    }

    private func unreadAsk(_ thread: ChatThread, _ store: ThreadStore) async -> Bool {
        guard thread.unread else { return false }
        return await last(thread, store) == "admin.ask"
    }

    private func api(_ store: ThreadStore) -> LChatAPI? {
        store.instance.baseURL.map { LChatAPI(baseURL: $0, token: store.instance.deviceToken, session: session) }
    }

    private func asking(_ store: ThreadStore) async -> Int? {
        struct Requests: Decodable { let requests: [AdminModel.Asking] }
        return await api(store)?.adminRead("/api/admin/join-requests", Requests.self).value?.requests.count
    }

    private static func chat(_ store: ThreadStore) -> ChatThread? { store.threads.first(where: \.isAdminChat) }

    private static func type(of blob: String, _ thread: ChatThread) -> String? {
        (try? GroupKey(base64url: thread.threadKeyB64))?.type(of: blob)
    }

    /// What the newest thing in the chat is.
    private func last(_ thread: ChatThread, _ store: ThreadStore) async -> String? {
        guard let blob = await api(store)?.logPage(thread: thread.id, before: nil)?.last?.blob else { return nil }
        return Self.type(of: blob, thread)
    }

    private var ready: Set<String> = []

    /// The chat has to be there to write in, and to know which release notes are
    /// new, even for an admin who only ever uses Admin's pages.
    func prepare(_ store: ThreadStore) async {
        let id = store.instance.id
        guard store.isAdmin, ready.insert(id).inserted else { return }
        guard let thread = await store.adminThread() else { ready.remove(id); return }
        await AdminNotes.bring(store.instance, thread: thread, myUserId: store.myUserId)
    }

    /// Somebody is looking at what a line is about, so it's read (the web's
    /// topicRead). Only when it's the newest thing there: anything after it
    /// hasn't been seen.
    func saw(_ place: AdminPlace, in store: ThreadStore) async {
        guard let thread = Self.chat(store), thread.unread, inUse() else { return }
        let about: String
        switch place {
        case .topic(.reports): about = "admin.report"
        case .topic(.invites), .asking: about = "admin.ask"
        default: return
        }
        if await last(thread, store) == about, let now = Self.chat(store), now.lastAt == thread.lastAt { store.markRead(now) }
    }
}

private extension GroupKey {
    func type(of blob: String) -> String? {
        struct Event: Decodable { var type: String? }
        return (try? decryptJSON(Event.self, blob: blob))?.type
    }
}
