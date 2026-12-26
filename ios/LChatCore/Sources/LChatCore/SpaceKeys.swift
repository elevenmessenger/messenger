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
// (SavedInstance.sameIdentity), and then each device keeps its own token too.
//
// A device its space has turned away takes the list's copy, key and all, once the
// space has said that copy works. Its own key is set aside rather than lost, as
// it may be the only one. If the list has nothing better, nothing changes.
//
// Starting fresh gives the person a new list, and home deletes the old one after
// 30 days. So a key counts as saved only once the new list has it too: until
// then this device's copy may be the last. What the old list held is still
// remembered, so its keys are never taken for newer ones. Combining two accounts
// can change the date on a list that was never replaced (laterFresh in
// home/web/static/lockedout.js). That list still has its keys, so reading it
// settles those at once, and the rest cost a question at sign-out at most.
//
// Kept in the keychain, as the spaces are, and wiped with them at sign-out
// (AppReset clears the whole service). Apart from keys set aside, only public
// keys are remembered.
public struct SpaceKeys: Codable, Equatable {
    struct Space: Codable, Equatable {
        /// Every key seen in the list for this space, the latest last.
        var saved: [String] = []
        /// Those of them not seen since the person last started fresh.
        var beforeFresh: [String]?
        /// The key made here by joining, until the list has it.
        var joined: String?
        /// Keys the list doesn't have, replaced here by the list's or by joining again.
        var setAside: [SavedInstance]?
    }
    var spaces: [String: Space] = [:]
    /// The "started fresh" date on the list last seen.
    var freshAt: Double?

    public init() {}

    /// The person joined this space on this device. A key the list has already
    /// held isn't a new one, however it got here. `ours` is the copy it replaces:
    /// if the list doesn't have that key, it's set aside.
    public mutating func joined(_ inst: SavedInstance, over ours: SavedInstance?) {
        guard !inst.userPriv.isEmpty else { return }
        if let ours, !ours.userPriv.isEmpty, !ours.sameIdentity(as: inst), isUnsaved(ours) { setAside(ours) }
        guard spaces[inst.origin]?.saved.contains(inst.userPub) != true else { return }
        spaces[inst.origin, default: Space()].joined = inst.userPub
    }

    private mutating func setAside(_ ours: SavedInstance) {
        var aside = (spaces[ours.origin]?.setAside ?? []).filter { !$0.sameIdentity(as: ours) }
        aside.append(ours)
        spaces[ours.origin, default: Space()].setAside = aside
    }

    /// The list as it is now, just read or just written. A key joined here stops
    /// waiting once the list has it, or once the list has moved on without it.
    public mutating func saw(_ list: HomeVault.Contents) {
        saw(list.servers.compactMap { s in
            s.credentials.flatMap { $0.userPriv.isEmpty ? nil : (s.url, $0.userPub) }
        }, freshAt: list.freshAt)
    }

    /// Any other date means another list, an earlier one too: it comes from the
    /// clock of whichever device started fresh.
    mutating func saw(_ list: [(url: String, pub: String)], freshAt at: Double?) {
        if at != freshAt {
            freshAt = at
            for (url, space) in spaces { spaces[url]?.beforeFresh = space.saved }
        }
        list.forEach { saw($0.pub, at: $0.url) }
    }

    mutating func saw(_ pub: String, at origin: String) {
        var space = spaces[origin] ?? Space()
        if space.joined == pub || space.saved.last != pub { space.joined = nil }
        space.saved.removeAll { $0 == pub }
        space.saved.append(pub)
        space.beforeFresh?.removeAll { $0 == pub }
        space.setAside?.removeAll { $0.userPub == pub } // the list has it now
        spaces[origin] = space
    }

    /// The list has never held this device's key, as far as it knows, or not
    /// since the person started fresh.
    public func isUnsaved(_ inst: SavedInstance) -> Bool {
        guard let space = spaces[inst.origin], space.saved.contains(inst.userPub) else { return true }
        return space.beforeFresh?.contains(inst.userPub) == true
    }

    /// Every such key this device holds, set aside or in use: what signing out
    /// would lose.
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

    /// The list's copy of a space landing on a device that has the space. A key
    /// that was never saved stays while it works here: this is the only copy of
    /// it. With the same key, so does this device's token: the list's is usually
    /// another device's, and signing out there would end this device's session
    /// too. Turned away here, only a copy the space accepts lands.
    public func landing(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        guard !ours.userPriv.isEmpty else { return saved }
        let same = ours.sameIdentity(as: saved), refused = Self.isRefused(ours.deviceToken)
        let member = Self.member(saved.deviceToken)
        if refused ? member == nil : !same && isUnsaved(ours) {
            var out = ours
            (out.starred, out.archived, out.groupName) = (saved.starred, saved.archived, saved.groupName)
            return out
        }
        var out = saved.keepingSeed(from: ours)
        if same, !refused, !ours.deviceToken.isEmpty { out.deviceToken = ours.deviceToken }
        // Another key can be another member: without the space's word, look it up again.
        if refused || !same { out.myUserId = member ?? "" }
        return out
    }

    /// `landing`, for real: a key the list's replaces is set aside first, and if
    /// that can't be stored it isn't replaced.
    public func land(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        let out = landing(saved, on: ours)
        guard !ours.userPriv.isEmpty, !ours.sameIdentity(as: out), isUnsaved(ours) else { return out }
        let kept = Self.update { $0.setAside(ours) }
        return kept == Self.load() ? out : ours
    }

    /// The device's spaces, with the list's credentials in any that turned it
    /// away and that `check` found work. The same spaces when there are none.
    public func rescued(_ instances: [SavedInstance], from servers: [HomeVault.Server]) -> [SavedInstance] {
        instances.map { ours in
            guard Self.isRefused(ours.deviceToken),
                  let c = servers.first(where: { $0.url == ours.origin })?.credentials,
                  Self.member(c.token) != nil else { return ours }
            var saved = ours
            (saved.deviceToken, saved.userPub, saved.userPriv, saved.userPqPriv) = (c.token, c.userPub, c.userPriv, c.userPqPriv)
            if let name = c.name, !name.isEmpty { saved.screenName = name }
            return land(saved, on: ours)
        }
    }

    // ---- tokens a space has turned away or accepted, this run ----

    /// Posted on the main thread when a token joins them.
    public static let tokenRefused = Notification.Name("lchat.space.tokenRefused")
    private nonisolated(unsafe) static var refused: Set<String> = []
    private nonisolated(unsafe) static var asking: Set<String> = []
    /// Tokens from the list the space accepted, and whose they are.
    private nonisolated(unsafe) static var members: [String: String] = [:]

    static func refuse(_ token: String) { lock.withLock { _ = refused.insert(token); members[token] = nil } }
    static func accept(_ token: String, as uid: String) { lock.withLock { members[token] = uid } }
    private static func member(_ token: String) -> String? { lock.withLock { members[token] } }
    public static func isRefused(_ token: String) -> Bool { lock.withLock { refused.contains(token) } }

    /// ChatSocket was answered 403. The hosting edge can say that by itself, so
    /// ask the space before believing it: only its own "not a member" counts.
    static func ask(_ base: URL, about token: String, session: URLSession = LChatAPI.sharedSession) async {
        guard lock.withLock({ !refused.contains(token) && asking.insert(token).inserted }) else { return }
        defer { lock.withLock { _ = asking.remove(token) } }
        await look(base, token, session)
        guard isRefused(token) else { return }
        await MainActor.run { NotificationCenter.default.post(name: tokenRefused, object: nil) }
    }

    /// For each space that turned this device away, ask it whether the list's
    /// copy works. True if one does, and `rescued` has something to do.
    static func check(_ servers: [HomeVault.Server], for instances: [SavedInstance],
                             session: URLSession = LChatAPI.sharedSession) async -> Bool {
        var found = false
        for ours in instances where isRefused(ours.deviceToken) {
            guard let c = servers.first(where: { $0.url == ours.origin })?.credentials, !c.userPriv.isEmpty,
                  !c.token.isEmpty, !isRefused(c.token), let base = ours.baseURL else { continue }
            await look(base, c.token, session)
            if member(c.token) != nil { found = true }
        }
        return found
    }

    /// The space's own word on a token, if it gives one.
    private static func look(_ base: URL, _ token: String, _ session: URLSession) async {
        struct Me: Decodable { var user_id: String?, error: String? }
        var me = URLComponents(url: base.appending(path: "/api/me"), resolvingAgainstBaseURL: false)
        me?.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = me?.url, let (data, resp) = try? await session.data(from: url),
              let said = try? JSONDecoder().decode(Me.self, from: data) else { return }
        switch (resp as? HTTPURLResponse)?.statusCode {
        case 403 where said.error == "not a member": refuse(token)
        case 200: if let uid = said.user_id, !uid.isEmpty { accept(token, as: uid) }
        default: break
        }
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

// 🤖 The app's list of spaces, on either platform.
public protocol SpaceHolder: AnyObject {
    var instances: [SavedInstance] { get }
    /// The same spaces, some with another key or token. Kept and stored.
    func rekey(_ instances: [SavedInstance])
}

public extension SpaceHolder {
    /// The saved list, read at most every 20 seconds, unless a space has turned
    /// this device away: then the list may hold the way back in, so look now.
    func pullList() async -> HomeVault.Contents? {
        await HomeSync.pull(minInterval: instances.contains { SpaceKeys.isRefused($0.deviceToken) } ? 0 : 20)
    }

    /// After any read of the list: a space that turned this device away gets the
    /// list's key, if the space says that one works. Otherwise nothing changes,
    /// and the person is told (SignedOutBySpace).
    @discardableResult
    func rescueSpaces(from servers: [HomeVault.Server], removed: [HomeVault.Tombstone]?) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            let live = servers.filter { HomeVault.tombstonedAt(removed, url: $0.url) == 0 }
            guard let held = self?.instances else { return }
            let found = await SpaceKeys.check(live, for: held)
            guard let self else { return }
            if found {
                let next = SpaceKeys.load().rescued(self.instances, from: live)
                if next != self.instances { self.rekey(next) }
            }
            SignedOutBySpace.shared.read(live, for: self.instances)
        }
    }
}

extension SavedInstance {
    /// What an open chat was built with. When either part changes, a kept copy
    /// of it can no longer read or send, and is built again.
    public func seed(for thread: ChatThread) -> String { thread.threadKeyB64 + "|" + deviceToken }
}
