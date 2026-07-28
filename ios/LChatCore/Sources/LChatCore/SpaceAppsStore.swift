import Foundation

// 🤖 The per-instance store for space-wide app installs (docs/space-apps.md,
// docs/native-apps.md phase 1): fetches the hidden all-members space thread,
// unwraps its key from open_key under the INSTANCE key (no per-member wrap
// exists — membership is implicit), seeds the fold from the thread's
// encrypted slot-"apps" snapshot, catches up on newer events, and folds live
// spaceapps.* frames as they arrive. The folded list parks in the Keychain
// per origin — decrypted app names are user content, the ThreadListSnapshot
// posture — so a relaunch lists a space's installed apps before (or without)
// any network. ThreadStore owns one and prods it once the instance key is
// unwrapped; the platform socket handlers forward space_thread prods and the
// space thread's own msg/delete frames.
@MainActor
public final class SpaceAppsStore: ObservableObject {
    /// The folded install list, raw: every install in the log, unknown app
    /// names included. Filtering to apps this client can actually surface is
    /// a READ-time concern (the web's spaceAppsFor) and belongs to the
    /// registry consumers — old and new clients converge on the same log.
    @Published public private(set) var installs: [SpaceApps.Item] = []
    /// The space thread's id once fetched — the socket handlers use it to
    /// route the thread's live frames here. nil until fetched (or when the
    /// space has no thread yet).
    public private(set) var threadID: String?
    /// The space thread's AES key (base64url), for seeding a space app's
    /// webview surface — the same narrow-key handoff every app webview gets
    /// (never the instance key, never the private key). nil until unwrapped.
    public private(set) var threadKeyB64: String?

    private let instance: SavedInstance
    private var key: GroupKey?
    private var seed: [SpaceApps.Item] = []
    private var upTo: Int64 = 0
    private var events: [Int64: SpaceApps.Event] = [:]
    private var loaded = false   // one full network pass has completed
    private var hydrated = false
    // reload() refires from refresh passes and socket prods — coalesced the
    // same way ThreadStore.refresh is (see CoalescedRunner).
    private let gate = CoalescedRunner()

    public init(instance: SavedInstance) {
        self.instance = instance
    }

    /// One full pass if none has happened yet this launch — called from every
    /// ThreadStore refresh, so it must be a cheap no-op afterwards (the
    /// space_thread prod and live frames carry changes from then on).
    public func loadIfNeeded(instanceKeyB64: String?) async {
        guard !loaded else { return }
        await reload(instanceKeyB64: instanceKeyB64)
    }

    /// Fetch + unwrap + seed + catch-up, publishing and parking the result.
    /// Network failure keeps what we hold (never blank a list on a blip);
    /// a definitive "no space thread exists" folds to empty.
    public func reload(instanceKeyB64: String?) async {
        await gate.run { await self.pass(instanceKeyB64: instanceKeyB64) }
    }

    private func pass(instanceKeyB64 ikB64: String?) async {
        await hydrateIfNeeded()
        guard let base = instance.baseURL else { return }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        // nil = network error (keep held state); (nil, _) = no thread yet.
        guard let st = await api.spaceThread() else { return }
        guard let id = st.id else {
            threadID = nil
            key = nil
            threadKeyB64 = nil
            seed = []
            upTo = 0
            events = [:]
            loaded = true
            recompute()
            return
        }
        threadID = id
        if key == nil, let ikB64, !st.openKey.isEmpty,
           let ik = try? GroupKey(base64url: ikB64) {
            // open_key is the thread's AES key under the instance key, the
            // open-group envelope ({k}) — mirrors loadSpaceThread in shell.js.
            let openKey = st.openKey
            let unwrapped: (GroupKey, String)? = await Task.detached(priority: .userInitiated) {
                guard let payload = try? ik.decryptJSON(OpenKeyPayload.self, blob: openKey),
                      let raw = Data(base64urlEncoded: payload.k),
                      let k = try? GroupKey(rawKey: raw) else { return nil }
                return (k, payload.k)
            }.value
            key = unwrapped?.0
            threadKeyB64 = unwrapped?.1
        }
        // No instance key on this device (not granted yet): the thread exists
        // but we can't read it — keep the parked list and try again next prod.
        guard let key else { return }
        // Seed from the slot-"apps" snapshot (what the web saves on every fold
        // advance), then fold only events newer than its horizon — without
        // this an app installed long ago would be invisible once its event
        // fell out of any message window.
        if let state = await api.threadState(thread: id, slot: "apps"), !state.blob.isEmpty {
            let blob = state.blob
            let parsed = await Task.detached(priority: .userInitiated) {
                (try? key.decryptData(blob: blob)).flatMap(SpaceApps.parseSnapshot)
            }.value
            if let parsed {
                seed = parsed.seed
                upTo = parsed.upTo
                events = events.filter { $0.key > parsed.upTo }
            }
        }
        // Catch-up: page forward from the horizon (the web's seedAppState
        // walk). Bounded — a page short of the server's limit is the end.
        var cursor = upTo
        for _ in 0..<20 {
            let page = await api.messages(thread: id, after: cursor)
            guard !page.isEmpty else { break }
            for m in page where m.tombstone_of == nil {
                if let e = SpaceApps.event(m.blob, key: key) { events[m.id] = e }
            }
            guard let last = page.map(\.id).max(), last > cursor else { break }
            cursor = last
        }
        loaded = true
        recompute()
    }

    /// Fold one live hub frame for the space thread — the socket handlers
    /// route frames whose thread_id matches threadID here. msg folds the
    /// event; delete unfolds it (a retracted install/remove refolds cleanly
    /// because the fold is a pure recompute).
    public func handleLive(_ frame: ChatSocket.Frame) {
        guard let key, let id = frame.id else { return }
        switch frame.type {
        case "msg":
            guard let blob = frame.blob,
                  let e = SpaceApps.event(blob, key: key) else { return }
            guard events[id] != e else { return }
            events[id] = e
            recompute()
        case "delete":
            guard events.removeValue(forKey: id) != nil else { return }
            recompute()
        default:
            break
        }
    }

    private func recompute() {
        let folded = SpaceApps.fold(seed: seed, upTo: upTo, events: events)
        let changed = folded != installs
        if changed { installs = folded }
        // Park for next launch (hydrate reads it) — off-main, skipped when
        // nothing changed (recompute refires on every live frame).
        guard changed || !hydrated else { return }
        hydrated = true
        let snap = Snap(threadID: threadID, threadKeyB64: threadKeyB64, installs: folded)
        let origin = instance.origin
        Task.detached(priority: .utility) {
            SpaceAppsSnapshot.save(origin: origin, snap: snap)
        }
    }

    // Local-first: publish the last session's folded installs before any
    // network — entering a space you've been to lists its apps immediately,
    // and offline relaunch still lists them (the phase-1 acceptance).
    private func hydrateIfNeeded() async {
        guard !hydrated, !loaded else { return }
        hydrated = true
        let origin = instance.origin
        guard let snap = await Task.detached(priority: .userInitiated, operation: {
            SpaceAppsSnapshot.load(origin: origin)
        }).value else { return }
        guard !loaded, installs.isEmpty else { return } // a pass raced us — it wins
        threadID = threadID ?? snap.threadID
        if threadKeyB64 == nil, let parked = snap.threadKeyB64 {
            threadKeyB64 = parked
            key = try? GroupKey(base64url: parked)
        }
        installs = snap.installs
    }

    /// A synthetic ChatThread for a space app's webview surface — the space
    /// thread + its key wearing the app's identity, shaped for the existing
    /// app-pane machinery. Never listed in ThreadStore.threads; nil until
    /// the space thread has been fetched and its key unwrapped.
    public func surfaceThread(app: String, title: String, glyph: String) -> ChatThread? {
        guard let id = threadID, let keyB64 = threadKeyB64 else { return nil }
        return ChatThread(id: id, kind: "space", title: title, preview: "",
                          lastAt: 0, unread: false, pinned: false, hidden: false,
                          muted: nil, members: [], threadKeyB64: keyB64, avatar: nil,
                          isApp: true, appId: app, glyph: glyph, badge: "space")
    }

    /// The parked fold, one per origin. Keychain, not a file: installed app
    /// names (and who installed them) are decrypted user content — the
    /// ThreadListSnapshot posture.
    public struct Snap: Codable, Sendable {
        public var threadID: String?
        /// Optional: snaps parked before phase 4 don't carry it. Keychain,
        /// so parking the key matches the SharedThreadKeys posture.
        public var threadKeyB64: String?
        public var installs: [SpaceApps.Item]
    }
}

public enum SpaceAppsSnapshot {
    private static func account(_ origin: String) -> String { "space-apps|\(origin)" }

    public static func load(origin: String) -> SpaceAppsStore.Snap? {
        Keychain.load(SpaceAppsStore.Snap.self, account: account(origin))
    }

    /// Call off the main thread (recompute already does).
    public static func save(origin: String, snap: SpaceAppsStore.Snap) {
        Keychain.save(snap, account: account(origin))
    }

    public static func clear(origin: String) {
        Keychain.clear(account: account(origin))
    }
}
