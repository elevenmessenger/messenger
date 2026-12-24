import Foundation

// 🤖 Which of two different keys to a space wins: this device's, or the one in
// the person's saved list.
//
// A device used to write its own key over the list's every time it saved, a
// star included. So a phone that joined long ago put its old key back over one
// the person had since replaced on the web. Now a device replaces a saved key
// only when it can tell that it has the newer one:
//
//   - the person joined the space here, and that key hasn't been saved yet, and
//   - the list still holds the key it held when they did.
//
// Anything else is unsure, and then both survive: the list keeps its key, and
// this device keeps its own. Two copies of the SAME key are never in question
// (SavedInstance.sameIdentity), and then each device keeps its own token too,
// until the space turns it away. A Mac turned away takes the list's key too, but
// sets its own aside rather than lose what may be the only copy.
//
// Kept in the keychain, as the spaces are, and wiped with them at sign-out
// (AppReset clears the whole service). Apart from keys set aside, only public
// keys are remembered.
public struct SpaceKeys: Codable, Equatable {
    struct Space: Codable, Equatable {
        /// Every key seen in the list for this space, the latest last.
        var saved: [String] = []
        /// The key made here by joining, until the list has it.
        var joined: String?
        /// Keys the list has never held, whose token the space turned away here.
        var setAside: [SavedInstance]?
    }
    var spaces: [String: Space] = [:]

    public init() {}

    /// The person joined this space on this device. A key the list has already
    /// held isn't a new one, however it got here.
    public mutating func joined(_ inst: SavedInstance) {
        guard !inst.userPriv.isEmpty, isUnsaved(inst) else { return }
        spaces[inst.origin, default: Space()].joined = inst.userPub
    }

    /// The list as it is now, just read or just written. A key joined here stops
    /// waiting once the list has it, or once the list has moved on without it.
    public mutating func saw(_ servers: [HomeVault.Server]) {
        for s in servers { if let c = s.credentials, !c.userPriv.isEmpty { saw(c.userPub, at: s.url) } }
    }

    mutating func saw(_ pub: String, at origin: String) {
        var space = spaces[origin] ?? Space()
        if space.joined == pub || space.saved.last != pub { space.joined = nil }
        space.saved.removeAll { $0 == pub }
        space.saved.append(pub)
        space.setAside?.removeAll { $0.userPub == pub } // the list has it now
        spaces[origin] = space
    }

    /// The list has never held this device's key, as far as it knows.
    public func isUnsaved(_ inst: SavedInstance) -> Bool {
        spaces[inst.origin]?.saved.contains(inst.userPub) != true
    }

    /// Every key this device holds that the list has never held, set aside or in
    /// use: what signing out would lose.
    public func unsaved(_ instances: [SavedInstance]) -> [SavedInstance] {
        instances.filter { !$0.userPriv.isEmpty && isUnsaved($0) } + spaces.values.flatMap { $0.setAside ?? [] }
    }

    /// The space is gone from this device on purpose, and its keys go with it.
    public mutating func forgetSetAside(at origin: String) { spaces[origin]?.setAside = nil }

    /// Whether `inst`'s key goes over the different one saved in `creds`.
    func replaces(_ creds: [String: Any], with inst: SavedInstance) -> Bool {
        let pub = creds["userPub"] as? String ?? "", priv = creds["userPriv"] as? String ?? ""
        if priv.isEmpty { return true }
        if pub == inst.userPub && priv == inst.userPriv {
            // The same key: ours carries this device's token, worth saving while it works.
            return (creds["token"] as? String ?? "").isEmpty || !Self.isRefused(inst.deviceToken)
        }
        let space = spaces[inst.origin]
        return space?.joined == inst.userPub && space?.saved.last == pub
    }

    /// The list's copy of a space landing on a device that has the space (the
    /// Mac takes the list's key; the iPhone keeps its own). A key that was never
    /// saved stays while it works here: this is the only copy of it. With the same key, so does
    /// this device's token: the list's is usually another device's, and signing
    /// out there would end this device's session too.
    public func landing(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        guard !ours.userPriv.isEmpty else { return saved }
        if ours.sameIdentity(as: saved) {
            var out = saved.keepingSeed(from: ours)
            if !ours.deviceToken.isEmpty, !Self.isRefused(ours.deviceToken) { out.deviceToken = ours.deviceToken }
            return out
        }
        guard isUnsaved(ours), !Self.isRefused(ours.deviceToken) else {
            var out = saved
            out.myUserId = "" // another key can be another member: look it up again
            return out
        }
        var out = ours
        (out.starred, out.archived, out.groupName) = (saved.starred, saved.archived, saved.groupName)
        return out
    }

    /// `landing`, for real: a key the list's replaces is set aside first, and if
    /// that can't be stored it isn't replaced.
    public func land(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        let out = landing(saved, on: ours)
        guard !ours.userPriv.isEmpty, !ours.sameIdentity(as: out), isUnsaved(ours) else { return out }
        let kept = Self.update { keys in
            var aside = (keys.spaces[ours.origin]?.setAside ?? []).filter { !$0.sameIdentity(as: ours) }
            aside.append(ours)
            keys.spaces[ours.origin, default: Space()].setAside = aside
        }
        return kept == Self.load() ? out : ours
    }

    // ---- tokens a space has turned away, this run ----

    /// Posted on the main thread when a token joins them.
    public static let tokenRefused = Notification.Name("lchat.space.tokenRefused")
    private nonisolated(unsafe) static var refused: Set<String> = []
    private nonisolated(unsafe) static var asking: Set<String> = []

    static func refuse(_ token: String) { lock.withLock { _ = refused.insert(token) } }
    public static func isRefused(_ token: String) -> Bool { lock.withLock { refused.contains(token) } }

    /// ChatSocket was answered 403. The hosting edge can say that by itself, so
    /// ask the space before believing it: only its own "not a member" counts.
    static func ask(_ base: URL, about token: String, session: URLSession = LChatAPI.sharedSession) async {
        guard lock.withLock({ !refused.contains(token) && asking.insert(token).inserted }) else { return }
        defer { lock.withLock { _ = asking.remove(token) } }
        var me = URLComponents(url: base.appending(path: "/api/me"), resolvingAgainstBaseURL: false)
        me?.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = me?.url, let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 403,
              let said = try? JSONDecoder().decode([String: String].self, from: data),
              said["error"] == "not a member" else { return }
        refuse(token)
        await MainActor.run { NotificationCenter.default.post(name: tokenRefused, object: nil) }
    }

    // ---- stored ----

    private static let account = "lchat.space.keys", lock = NSLock()

    public static func load() -> SpaceKeys { Keychain.load(SpaceKeys.self, account: account) ?? SpaceKeys() }

    /// Change what's remembered, and return it.
    @discardableResult
    public static func update(_ change: (inout SpaceKeys) -> Void) -> SpaceKeys {
        lock.withLock {
            let before = load()
            var keys = before
            change(&keys)
            if keys != before { Keychain.save(keys, account: account) }
            return keys
        }
    }
}
