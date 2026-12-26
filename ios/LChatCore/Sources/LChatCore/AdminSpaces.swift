import Foundation

// 🤖 Which of this person's spaces they run, and how much is waiting in each:
// what the Mac's Settings lists under "Spaces you run". Asked while Settings is on
// screen, now and then, because a question wakes a space that's asleep; and noted
// by any space that's open. Which ones is remembered, so the
// list is there at once next time; a space that doesn't answer keeps its place.
@MainActor
public final class AdminSpaces: ObservableObject {
    public static let shared = AdminSpaces()

    /// Space id (SavedInstance.id) to how many reports and requests are waiting.
    @Published public private(set) var waiting: [String: Int]
    private let defaults: UserDefaults, session: URLSession
    private static let kept = "admin_spaces"
    static let every: TimeInterval = 5 * 60
    /// When each was last asked, whether or not it answered.
    var asked: [String: Date] = [:]

    init(defaults: UserDefaults = .standard, session: URLSession = LChatAPI.sharedSession) {
        (self.defaults, self.session) = (defaults, session)
        waiting = Dictionary((defaults.stringArray(forKey: Self.kept) ?? []).map { ($0, 0) }) { a, _ in a }
    }

    public func runs(_ id: String) -> Bool { waiting[id] != nil }

    /// What a space that's open knows: whether they're an admin of it.
    public func note(_ id: String, runs: Bool) {
        guard runs != self.runs(id) else { return }
        waiting[id] = runs ? 0 : nil
        defaults.set(waiting.keys.sorted(), forKey: Self.kept)
    }

    public func note(_ id: String, waiting n: Int) {
        if runs(id), waiting[id] != n { waiting[id] = n }
    }

    /// Asks each space that hasn't been asked lately. A few at a time: one that's
    /// asleep takes a while.
    public func look(at all: [SavedInstance], now: Date = .now) async {
        let instances = all.filter { now.timeIntervalSince(asked[$0.id] ?? .distantPast) >= Self.every }
        for i in instances { asked[i.id] = now }
        await withTaskGroup(of: Void.self) { group in
            for (i, instance) in instances.enumerated() {
                if i >= 4 { await group.next() }
                group.addTask { await self.look(at: instance) }
            }
        }
    }

    private func look(at instance: SavedInstance) async {
        struct Me: Decodable { let role: String } // an error is JSON too, without one
        guard let base = instance.baseURL else { return }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken, session: session)
        guard let me = try? await api.getJSON("/api/me", Me.self) else { return }
        note(instance.id, runs: me.role == "admin")
        guard me.role == "admin" else { return }
        struct Reports: Decodable { let reports: [AdminModel.Report] }
        struct Requests: Decodable { let requests: [AdminModel.Asking] }
        async let filed = api.adminRead("/api/admin/reports", Reports.self).value
        async let asking = api.adminRead("/api/admin/join-requests", Requests.self).value
        if let r = await filed?.reports, let q = await asking?.requests {
            note(instance.id, waiting: r.filter { $0.status == "open" }.count + q.count)
        }
    }
}
