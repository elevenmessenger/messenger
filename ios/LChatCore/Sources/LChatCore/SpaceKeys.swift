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
// until the space turns it away.
//
// Only public keys are remembered here. They sit in the keychain because the
// spaces do: the two are kept, and wiped at sign-out, together.
public struct SpaceKeys: Codable, Equatable {
    struct Space: Codable, Equatable {
        /// Every key seen in the list for this space, the latest last.
        var saved: [String] = []
        /// The key made here by joining, until the list has it.
        var joined: String?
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
        spaces[origin] = space
    }

    /// The list has never held this device's key, as far as it knows.
    public func isUnsaved(_ inst: SavedInstance) -> Bool {
        spaces[inst.origin]?.saved.contains(inst.userPub) != true
    }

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
    /// saved stays here: this is the only copy of it. With the same key, so does
    /// this device's token: the list's is usually another device's, and signing
    /// out there would end this device's session too.
    public func landing(_ saved: SavedInstance, on ours: SavedInstance) -> SavedInstance {
        guard !ours.userPriv.isEmpty else { return saved }
        if ours.sameIdentity(as: saved) {
            var out = saved.keepingSeed(from: ours)
            if !ours.deviceToken.isEmpty, !Self.isRefused(ours.deviceToken) { out.deviceToken = ours.deviceToken }
            return out
        }
        guard isUnsaved(ours) else { return saved }
        var out = ours
        (out.starred, out.archived, out.groupName) = (saved.starred, saved.archived, saved.groupName)
        return out
    }

    // ---- tokens a space has turned away, this run ----

    private nonisolated(unsafe) static var refused: Set<String> = []

    /// ChatSocket was answered 403: signed out somewhere else, or removed.
    static func refuse(_ token: String) { lock.withLock { _ = refused.insert(token) } }
    static func isRefused(_ token: String) -> Bool { lock.withLock { refused.contains(token) } }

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
