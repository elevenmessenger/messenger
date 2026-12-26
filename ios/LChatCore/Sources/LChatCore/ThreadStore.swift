import Foundation
import SwiftUI

// The per-instance sidebar model. Fetches the thread list, unwraps each thread's
// key *natively* (ECIES, via the user private key in the Keychain), and decrypts
// just enough — group names + last-message previews — to render the sidebar. The
// message feed itself is rendered by the webview, handed only the active thread's
// already-unwrapped key (ThreadStore never gives the webview the private key).
@MainActor
public final class ThreadStore: ObservableObject {
    @Published public var threads: [ChatThread] = []
    @Published public var instanceName: String = ""
    @Published public var loading = false
    @Published public var loadError: String?

    @Published public var roster: [RosterEntry] = []  // joined members (for the new-chat picker)

    // Per-instance feature gates (admin-set, default on) — the pickers hide
    // their bot/app entry points when off; the server enforces regardless.
    @Published public private(set) var botsEnabled = true
    @Published public private(set) var appsEnabled = true

    public let instance: SavedInstance
    public private(set) var myUserId: String
    private var instanceKeyB64: String?      // for member avatars (optional)

    // Space-wide app installs (docs/space-apps.md): folded from the hidden
    // space thread once the instance key is unwrapped. Owned here so its
    // lifecycle rides this store's; the platform socket handlers route the
    // space thread's frames to it (reloadSpaceApps / spaceApps.handleLive).
    public private(set) lazy var spaceApps = SpaceAppsStore(instance: instance)

    /// This space's app registry (docs/native-apps.md Layer 1) — the one
    /// source for app titles, glyphs, places, presentation, and pickers.
    public var registry: AppRegistry { AppRegistry.shared(origin: instance.origin) }
    private var connectedFetchedAt = Date.distantPast
    private var catalogHostKicked = false

    // The app's own preview hook, answered through the app host (the voice
    // surfaces' override): cached per (thread, last_at) so refresh churn
    // never re-queries an unchanged row.
    private var previewCache: [String: (at: Int64, text: String)] = [:]

    private func fillPreviews(_ queries: [PreviewQuery]) {
        // Cached answers apply immediately; only genuinely new last-events
        // ride to the host.
        var pending: [PreviewQuery] = []
        for q in queries {
            if let hit = previewCache[q.threadID], hit.at == q.at {
                applyPreview(q.threadID, at: q.at, text: hit.text)
            } else {
                pending.append(q)
            }
        }
        guard !pending.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  let t = self.threads.first(where: { !$0.threadKeyB64.isEmpty }) else { return }
            let host = CommandHostCache.shared.host(for: self.instance, thread: t,
                                                    myUserId: self.myUserId,
                                                    instanceKeyB64: self.instanceKeyB64)
            for q in pending {
                guard let text = await host.previewEvent(q.eventJSON, you: q.you) else { continue }
                self.previewCache[q.threadID] = (q.at, text)
                self.applyPreview(q.threadID, at: q.at, text: text)
            }
        }
    }

    private func applyPreview(_ threadID: String, at: Int64, text: String) {
        guard let i = threads.firstIndex(where: { $0.id == threadID }),
              threads[i].lastAt == at, threads[i].preview != text else { return }
        threads[i].preview = text
    }

    /// An apps_changed frame reached the sidebar socket (someone deployed or
    /// changed a custom/member app): invalidate the catalogue and re-pull
    /// through a command host — minting one if no page is alive to answer.
    public func refreshAppCatalog() {
        registry.invalidateLiveReport()
        guard let t = threads.first(where: { !$0.threadKeyB64.isEmpty }) else { return }
        let host = CommandHostCache.shared.host(for: instance, thread: t,
                                                myUserId: myUserId,
                                                instanceKeyB64: instanceKeyB64)
        // Reload, not just re-pull: a custom app is an ES module the page
        // imported at boot, so a live page can never report a new one. The
        // fresh boot's ready-pull reports the whole set (the latch above was
        // just dropped).
        host.reloadForCatalog()
    }
    // Sealed-branding latch: the decrypted name, resolved at most once per
    // store lifetime (see refresh — the resolver is a 600k-iteration PBKDF2).
    private var sealedInstanceName: String?
    private var sealedNameAttempted = false
    private var tierKeysB64: [String: String] = [:] // level id -> our unwrapped key
    private var tiers: [TierRow] = []               // /api/tiers rows, personalised
    private var rosterLabels: [String: String] = [:]

    // Per-viewer names (#577): what *I* call people, opened from the sealed
    // blob only this member's devices can read. displayLabels is the resolved
    // view (my name for them → their published name) display surfaces read.
    @Published public private(set) var nicknames: [String: NicknameEntry] = [:]
    private var displayLabels: [String: String] = [:]

    /// A copy of the resolved sender-name map (uid → the name THIS member
    /// shows for them) for surfaces that resolve senders off the main actor —
    /// the Mac's notification banners, mirroring the iOS extension's parked
    /// `entry.names` lookup.
    public var senderLabels: [String: String] { displayLabels }
    private var nicknamesVersion: Int64 = 0
    // Ops this device has made that the server copy may not have yet
    // (uid → entry, nil = cleared): saves re-read the server blob and replay
    // these on top — the web client's journal (shell.js), mirrored.
    private var nicknameOps: [String: NicknameEntry?] = [:]

    // Muted people (#578): who I've muted, opened from the sealed prefs blob
    // (/api/prefs) — the same seal-to-my-own-key + CAS shape as nicknames.
    // Their messages fold to a quiet stub and never notify; nothing changes
    // for them, and the server never learns who's muted.
    @Published public private(set) var mutedPeople: Set<String> = []
    private var prefsVersion: Int64 = 0

    // Blocked people (#578): who I've blocked. Unlike mutes the record lives
    // SERVER-side — it's what enforces no new contact (DMs, group adds,
    // pushes) — so it's a plain uid list read on refresh, not a sealed pref.
    @Published public private(set) var blockedPeople: Set<String> = []
    // uid → true (mute) / false (unmute), pending sync — the nicknames journal
    // shape, replayed over a fresh server read on every save.
    private var mutedOps: [String: Bool] = [:]

    // The fetch service this instance prefers for unfurls (docs/fetch.md),
    // latched from FeatureGates on refresh. Lives here because `api` below is
    // computed fresh per access — state set on one copy would evaporate.
    private var fetchServiceURL = ""

    private var api: LChatAPI? {
        guard let base = instance.baseURL else { return nil }
        var a = LChatAPI(baseURL: base, token: instance.deviceToken)
        a.fetchURL = fetchServiceURL
        return a
    }

    public init(instance: SavedInstance) {
        self.instance = instance
        self.myUserId = instance.myUserId
    }

    /// The unwrapped instance key (base64url), handed to the webview so it can show
    /// member profile photos. nil until loaded / if we haven't been granted it.
    public func instanceKey() -> String? { instanceKeyB64 }

    /// Whether this member holds the admin role — my own roster entry carries it.
    /// Gates admin-only UI (the Admin app's picker rows) as a nicety only: the
    /// server re-checks the role on every admin API call. False until the roster
    /// loads, so the rows simply appear with it.
    public var isAdmin: Bool {
        roster.first { $0.user_id == myUserId }?.role == "admin"
    }

    /// The photo source for a roster member — their profile photo (instance-key
    /// encrypted), or nil if they have none / we lack the key or address. For the
    /// new-chat picker. Mirrors avatarFor in web/static/chat.js.
    public func avatarSource(for entry: RosterEntry) -> AvatarSource? {
        memberAvatar(entry.avatar)
    }

    // A member's profile photo (instance key), from their blob id. Shared by the
    // picker and the DM/self thread rows built in refresh().
    private func memberAvatar(_ blobID: String?) -> AvatarSource? {
        guard let blobID, !blobID.isEmpty, let key = instanceKeyB64,
              let base = instance.baseURL else { return nil }
        return AvatarSource(blobID: blobID, keyB64: key, baseURL: base, token: instance.deviceToken)
    }

    /// Local-first render: publish the last session's folded rows (parked in
    /// the Keychain by refresh) so entering a space you've been to shows its
    /// chats immediately — the network refresh then reconciles in the
    /// background, however long it takes. A no-op once anything is loaded, so
    /// the loading scene is a truly-first-visit state.
    public func hydrate() async {
        guard threads.isEmpty else { return }
        // Touch the registry before the first rows publish: its init pushes
        // the seed's decoration (app symbols/marks) into AppIdentity, so the
        // first frame's rows wear their chrome instead of flashing emoji.
        _ = registry
        let origin = instance.origin
        let span = Perf.begin("threads.hydrate", slowMs: 500)
        defer { span.end() }
        guard let snap = await Task.detached(priority: .userInitiated, operation: {
            ThreadListSnapshot.load(origin: origin)
        }).value else { return }
        guard threads.isEmpty else { return } // a refresh raced us — it wins
        threads = snap.rows
        if instanceName.isEmpty { instanceName = snap.name }
    }

    // Overlap-proofing: refresh() is called from every socket frame (via the
    // list view's debounce, which a >1s pass still outlives), inboxPing,
    // foregrounding, and pull-to-refresh — uncoalesced, those overlapped into
    // duplicate concurrent /api/threads fetches whose stacked publishes were
    // the 2026-07-20 trace's frame hitches (see CoalescedRunner).
    private let refreshGate = CoalescedRunner()

    public func refresh() async {
        await refreshGate.run { await self.refreshPass() }
    }

    private func refreshPass() async {
        guard let api else { loadError = "This instance's address is invalid."; return }
        // The published spinner only matters before the first rows exist —
        // steady-state refreshes (every message anywhere lands here) must not
        // toggle a @Published var twice per pass: each objectWillChange
        // re-renders the whole chat list AND re-evaluates the pushed chat
        // screen (#465).
        let showSpinner = threads.isEmpty
        if showSpinner { loading = true }
        // Refires on every socket frame, so the budget is generous — only a
        // genuinely wedged refresh (slow roster + key unwraps) should record.
        let span = Perf.begin("threads.refresh", slowMs: 2500)
        defer {
            if showSpinner { loading = false }
            span.end("\(threads.count) threads")
        }

        await api.ensurePubkey(instance.userPub)

        // Independent of the fetches below — runs concurrently, off the hot
        // path (refresh refires on every socket frame).
        async let nickFetchAsync = api.nicknames()
        async let prefsFetchAsync = api.prefs()
        async let gatesAsync = api.featureGates()
        async let blocksAsync = api.blocks()

        let people = await api.roster()
        if myUserId.isEmpty, let me = people.first(where: { $0.public_key == instance.userPub }) {
            myUserId = me.user_id
        }
        // Full status, not just our wrapped copy: `have` is what tells a
        // keyless member the key EXISTS and holders can be nudged (#1376).
        let instanceKeyState = await api.instanceKeyStatus()
        let wrappedInstanceKey = instanceKeyState?.wrapped
        // Sealed branding: groupName() deliberately degrades to "" on a sealed
        // instance — we're a member, so open the blob via the instance-key
        // copy of B (SealedBranding.swift). LATCHED to one resolution per
        // store lifetime: refresh() refires on every socket frame, and the
        // resolver costs an authed GET plus a 600k-iteration PBKDF2 — the
        // fetched "" must never clobber a name we already resolved.
        let fetchedName = await api.groupName()
        if !fetchedName.isEmpty {
            if instanceName != fetchedName { instanceName = fetchedName }
        } else if let sealed = sealedInstanceName {
            if instanceName != sealed { instanceName = sealed }
        } else if !sealedNameAttempted {
            sealedNameAttempted = true
            if let opened = await SealedBrandingResolver.open(api: api, userPrivPkcs8B64: instance.userPriv),
               let name = opened.branding.name, !name.isEmpty {
                sealedInstanceName = name
                instanceName = name
            }
        }
        let serverThreads = await api.threads()
        let tierRows = await api.tiers()
        // nil = fetch failed (keep what we hold); "" = genuinely never set.
        let nickFetch = await nickFetchAsync
        let prefsFetch = await prefsFetchAsync
        let gates = await gatesAsync
        if botsEnabled != gates.botsEnabled { botsEnabled = gates.botsEnabled }
        if appsEnabled != gates.appsEnabled { appsEnabled = gates.appsEnabled }
        // Route unfurls through the instance's preferred fetch service. nil =
        // the gates read failed — keep the routing we hold (a blip must not
        // reroute); "" is a real answer (the instance says unfurl locally).
        // The registry copy is what reaches LChatAPI values built elsewhere
        // (ChatFeedModel constructs its own — see FetchService).
        if let fetchURL = gates.fetchURL {
            fetchServiceURL = fetchURL
            if let host = instance.baseURL?.host {
                FetchService.shared.setURL(fetchURL, forInstanceHost: host)
            }
        }
        // nil = fetch failed — keep the held set rather than "unblocking"
        // everyone over a network blip.
        if let blocked = await blocksAsync, blockedPeople != Set(blocked) {
            blockedPeople = Set(blocked)
        }

        // ALL crypto in one detached pass — the instance-key unwrap, roster
        // labels, per-thread ECDH unwraps, previews, titles, app ids. refresh()
        // fires on any instance activity via the live sockets, so the main
        // actor must only publish the finished rows (each unwrap alone is a
        // milliseconds-scale P-256 agreement; each preview/title an AES open).
        let inst = instance
        let uid = myUserId
        // Only adopt a server nicknames copy at least as new as what we hold —
        // a slow refresh that read BEFORE our save landed must not stomp it.
        let nickBlob = (nickFetch != nil && nickFetch!.version >= nicknamesVersion)
            ? nickFetch?.blob : nil
        let heldNicknames = nicknames
        let pendingOps = nicknameOps
        // The prefs blob (muted people) rides the same rules: adopt only a
        // copy at least as new as ours; nil (failed fetch) keeps what we hold.
        let prefsBlob = (prefsFetch != nil && prefsFetch!.version >= prefsVersion)
            ? prefsFetch?.blob : nil
        let heldMuted = mutedPeople
        let pendingMutedOps = mutedOps
        // Snapshot the app catalogue on the main actor (AppRegistry is
        // MainActor state; the fold runs detached) — titles, glyphs, and
        // no-activity blurbs all come from it now.
        let manifests = registry.manifests
        let folded = await Task.detached(priority: .userInitiated) {
            Self.fold(instance: inst, myUserId: uid, peopleIn: people,
                      wrappedInstanceKey: wrappedInstanceKey, serverThreads: serverThreads,
                      nicknamesBlob: nickBlob, heldNicknames: heldNicknames,
                      pendingOps: pendingOps, prefsBlob: prefsBlob,
                      heldMuted: heldMuted, pendingMutedOps: pendingMutedOps,
                      tierRows: tierRows, manifests: manifests)
        }.value
        instanceKeyB64 = folded.instanceKeyB64
        // Keyless self-heal (#1376): while the key exists but no copy is
        // wrapped to us, keep prodding online holders — a keyless member
        // renders everyone as "Someone" until the grant lands.
        updateKeylessNudge(keyExists: !(instanceKeyState?.have.isEmpty ?? true))
        // A name accepted while keyless (setScreenName / the welcome flow's
        // name step) publishes the moment the key arrives; cleared only once
        // the server verifiably took the blob, so a failed post retries on
        // the next pass.
        if let ik = instanceKeyB64, let parked = PendingLabel.peek(instanceID: instance.id),
           await publishLabel(parked, ikB64: ik) {
            PendingLabel.clear(instanceID: instance.id)
            // The pass that just folded read the roster BEFORE this publish —
            // queue a trailing pass so the fresh label lands in the rows.
            Task { [weak self] in await self?.refresh() }
        }
        tierKeysB64 = folded.tierKeysB64
        tiers = tierRows
        // A level we belong to whose key hasn't reached this device: prod the
        // holders (keyless), mirroring the web's loadTiers auto-nudge.
        for row in tierRows where (row.mine ?? false)
            && (row.wrapped ?? "").isEmpty && !(row.have ?? []).isEmpty {
            let id = row.id
            Task { await api.nudgeTier(id) }
        }
        // Publish only real changes: most activity-driven refreshes fold to
        // the exact rows already showing (e.g. a message in the open chat its
        // own feed already rendered), and an unchanged publish still costs a
        // full list diff + reconfigure and a chat-screen body pass on main.
        if roster != folded.people { roster = folded.people }
        verifyInviteBindings() // KT: check any invitees we hold bind keys for (#573)
        rosterLabels = folded.rosterLabels
        // 🤖 Same rule for the two per-viewer maps below: they almost never
        // change between passes, but a bare assignment still fires
        // objectWillChange — which re-ran every mounted chat screen (and the
        // Mac feed it rebuilds) after every message anywhere in the space.
        if nicknames != folded.nicknames { nicknames = folded.nicknames }
        if let nf = nickFetch, nf.version >= nicknamesVersion { nicknamesVersion = nf.version }
        displayLabels = folded.displayLabels
        if mutedPeople != folded.mutedPeople { mutedPeople = folded.mutedPeople }
        if let pf = prefsFetch, pf.version >= prefsVersion { prefsVersion = pf.version }
        pushMutedPeople()
        // A save that failed earlier left ops queued — retry off this refresh
        // (the web twin's queueNickRetry; without it a rename could be lost).
        if !nicknameOps.isEmpty { queueNickRetry(delay: 0) }
        if !mutedOps.isEmpty { queuePrefsRetry(delay: 0) }
        // Hand the fresh names to the native feed models (live and parked) —
        // bubble headers resolve senders by uid, my name for them winning.
        NativeFeedModelCache.shared.updateSenderNames(instance: instance.id,
                                                      labels: folded.displayLabels)
        // And the @mention index the bubbles style "@Name" runs against:
        // published labels to MATCH (a mention travels as text every member
        // resolves), my names to DISPLAY, yourself bold-but-not-tappable —
        // the web chatHost's mentionNames/mentionDisplay/mentionable in one.
        NativeFeedModelCache.shared.updateMentionIndex(
            instance: instance.id, index: currentMentionIndex())
        // Park every member's decrypted profile photo (downscaled) in the
        // shared cache — the way the fold parks thread keys in
        // SharedThreadKeys — so the notification extension can show a sender's
        // face on the banner. Off-main; only changed photos actually fetch.
        let origin = instance.origin
        let avatars = folded.people.map { ($0.user_id, avatarSource(for: $0)) }
        Task.detached(priority: .utility) {
            await SharedAvatarCache.sync(origin: origin, avatars: avatars)
        }
        for (tid, mark) in folded.readMarks {
            serverReadMarks[tid] = max(serverReadMarks[tid] ?? 0, mark)
            // Forward-only fold into the device-local watermark. Moved here from
            // the detached fold() so every UserDefaults write stays on the main
            // actor (see fold()); mark == 0 means the server had no watermark.
            if mark > ReadState.lastSeen(instance: instance.id, thread: tid) {
                ReadState.setLastSeen(instance: instance.id, thread: tid, at: mark)
            }
        }
        // A zero-thread fetch against rows we already hold is almost certainly
        // a failed/offline fetch (the API calls degrade to empty) — keep what
        // we have and let the next refresh reconcile, rather than blanking a
        // list the member is looking at (and its snapshot with it).
        if !folded.rows.isEmpty || threads.isEmpty {
            if threads != folded.rows {
                // Debug tap (Mac's ThreadDebug window): surface every unread
                // flip a refresh causes, with the old and new rows — the dot
                // is recomputed here from server truth + the local watermark,
                // so a "phantom" flip is only diagnosable at this seam.
                if let tap = Self.debugUnreadChanged {
                    let old = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
                    for row in folded.rows {
                        if let prev = old[row.id], prev.unread != row.unread {
                            tap(instance, prev, row)
                        }
                    }
                }
                threads = folded.rows
            }
        }
        // Park the rows for next time: the hydrate() above is what makes
        // re-entering a space instant across launches. Off-main, dedup-skipped
        // (refresh refires on every socket frame; Keychain writes aren't free).
        if !folded.rows.isEmpty {
            let name = instanceName
            let rows = folded.rows
            Task.detached(priority: .utility) {
                ThreadListSnapshot.save(origin: origin, name: name, rows: rows)
            }
        }
        fillPreviews(folded.previewQueries)
        // Space-wide installs: one full pass once the instance key is known —
        // a cheap no-op on every later refresh (space_thread prods and the
        // space thread's live frames carry changes from then on).
        let ik = instanceKeyB64
        Task { await spaceApps.loadIfNeeded(instanceKeyB64: ik) }
        // The catalogue's live report needs a page that runs the app framework
        // (custom + member apps only exist there) — an all-native session may
        // never open one, so mint the command host for any thread once per
        // launch (the doc's "appCatalog() is thread-independent, any live
        // embed can serve it"). It reports the catalogue when it boots.
        if !registry.hasLiveReport, !catalogHostKicked,
           let t = threads.first(where: { !$0.threadKeyB64.isEmpty }) {
            catalogHostKicked = true
            _ = CommandHostCache.shared.host(for: instance, thread: t,
                                             myUserId: myUserId,
                                             instanceKeyB64: instanceKeyB64)
        }
        // Connected services (the pickers' service-app gate) — refresh fires
        // on every socket frame, so throttle the fetch to once a minute.
        if Date().timeIntervalSince(connectedFetchedAt) > 60 {
            connectedFetchedAt = Date()
            Task { [weak self] in
                guard let self, let api = self.api,
                      let services = await api.connectedServices() else { return }
                self.registry.updateConnected(services)
            }
        }
    }

    /// A space_thread prod (the content-free "it was just created" frame) or
    /// any other reason to re-pull: full refetch + refold.
    public func reloadSpaceApps() async {
        await spaceApps.reload(instanceKeyB64: instanceKeyB64)
    }

    // Everything refresh() publishes, computed off the main actor.
    private struct Folded {
        var instanceKeyB64: String?
        var tierKeysB64: [String: String]  // level id -> unwrapped key (ours)
        var people: [RosterEntry]
        var rosterLabels: [String: String]
        // Per-viewer names: the opened map, and labels with my names resolved
        // in (what titles, sender headers, and member lists display).
        var nicknames: [String: NicknameEntry]
        var displayLabels: [String: String]
        // Muted people (#578), opened from the sealed prefs blob with the
        // pending ops replayed — the nicknames treatment, mirrored.
        var mutedPeople: Set<String>
        var rows: [ChatThread]
        // Raw server read watermarks by thread — merged into serverReadMarks
        // on the main actor (the fold runs detached and can't touch it).
        var readMarks: [String: Int64]
        // Threads whose last event is an app event: the app's preview hook
        // gets the final say, answered async by the app host.
        var previewQueries: [PreviewQuery]
    }

    struct PreviewQuery: Sendable {
        let threadID: String
        let at: Int64
        let eventJSON: String
        let you: Bool
    }

    nonisolated private static func fold(instance: SavedInstance, myUserId: String,
                                         peopleIn: [RosterEntry],
                                         wrappedInstanceKey: String?,
                                         serverThreads: [ServerThread],
                                         nicknamesBlob: String?,
                                         heldNicknames: [String: NicknameEntry],
                                         pendingOps: [String: NicknameEntry?],
                                         prefsBlob: String? = nil,
                                         heldMuted: Set<String> = [],
                                         pendingMutedOps: [String: Bool] = [:],
                                         tierRows: [TierRow] = [],
                                         manifests: [String: AppManifest] = [:]) -> Folded {
        var people = peopleIn
        var instanceKeyB64: String?
        var instanceGroupKey: GroupKey?
        if let wrapped = wrappedInstanceKey,
           let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: instance.userPriv) {
            instanceKeyB64 = raw.base64urlEncodedString()
            instanceGroupKey = try? GroupKey(rawKey: raw)
        }
        // Our access-level keys: the same ECIES wrap as the instance key, one
        // per level we hold — they unwrap gated groups' open_keys below.
        var tierKeysB64: [String: String] = [:]
        var tierGroupKeys: [String: GroupKey] = [:]
        for row in tierRows {
            guard let w = row.wrapped, !w.isEmpty,
                  let raw = try? ECIES.unwrap(wrappedB64: w, privPkcs8B64: instance.userPriv)
            else { continue }
            tierKeysB64[row.id] = raw.base64urlEncodedString()
            tierGroupKeys[row.id] = try? GroupKey(rawKey: raw)
        }

        // Screen names arrive encrypted under the instance key (label_blob); the
        // server blanks the plaintext `label` once a name is set that way, so
        // without this the sidebar shows people (and DM titles) as empty. Decrypt
        // into `.label` — bots / not-yet-migrated people keep their plaintext one.
        // Mirrors decryptRosterLabels in web/static/chat.js.
        if let ik = instanceGroupKey {
            for i in people.indices {
                if let blob = people[i].label_blob, !blob.isEmpty,
                   let name = try? ik.decryptString(blob: blob), !name.isEmpty {
                    people[i].label = name
                }
                people[i].decryptProfileDetails(using: ik)
            }
        }
        let rosterLabels = Dictionary(people.map { ($0.user_id, $0.label) },
                                      uniquingKeysWith: { a, _ in a })
        // Per-viewer names (#577): open my sealed overrides (a fetch failure
        // keeps what this store already held — never "forget" names on a
        // blip), then resolve every label through them for display surfaces.
        var nicknames = heldNicknames
        if let blob = nicknamesBlob {
            if blob.isEmpty {
                nicknames = [:]
            } else if let opened = try? Nicknames.open(blobB64: blob, privPkcs8B64: instance.userPriv) {
                nicknames = opened
            }
        }
        // Replay this device's not-yet-landed ops on top of the server copy —
        // a rename whose save failed must not visibly revert (it stays applied
        // here and the queued save retries until it lands).
        for (uid, entry) in pendingOps {
            if let entry { nicknames[uid] = entry } else { nicknames.removeValue(forKey: uid) }
        }
        let displayLabels = rosterLabels.reduce(into: [String: String]()) { out, kv in
            out[kv.key] = Nicknames.displayName(nicknames[kv.key], label: kv.value)
        }
        // Muted people (#578): the same adopt-or-hold + replay dance as the
        // nicknames above — a blip never reads as "nobody muted", and a mute
        // whose save hasn't landed yet must not visibly unmute on refresh.
        var mutedPeople = heldMuted
        if let blob = prefsBlob {
            if blob.isEmpty {
                mutedPeople = []
            } else if let opened = try? ModPrefs.open(blobB64: blob, privPkcs8B64: instance.userPriv) {
                mutedPeople = opened
            }
        }
        for (uid, on) in pendingMutedOps {
            if on { mutedPeople.insert(uid) } else { mutedPeople.remove(uid) }
        }
        // Member profile-photo blob ids, for DM/self avatars (decrypted under the
        // instance key, like the labels above). Groups use their own thread key.
        let rosterAvatars = Dictionary(
            people.compactMap { e in e.avatar.map { (e.user_id, $0) } },
            uniquingKeysWith: { a, _ in a })

        // A member's profile photo (instance key) — DM/self rows and the picker.
        func memberAvatar(_ blobID: String?) -> AvatarSource? {
            guard let blobID, !blobID.isEmpty, let key = instanceKeyB64,
                  let base = instance.baseURL else { return nil }
            return AvatarSource(blobID: blobID, keyB64: key, baseURL: base,
                                token: instance.deviceToken)
        }

        var rows: [ChatThread] = []
        var readMarks: [String: Int64] = [:]
        var previewQueries: [PreviewQuery] = []
        for t in serverThreads {
            // Two key sources: the normal per-member ECIES wrap, or — for an
            // open community group joined self-serve, which has no per-member
            // copy — open_key, the thread key encrypted under the instance key
            // (mirrors loadThreads in web/static/shell.js). No usable key →
            // can't decrypt anything about this thread; skip it.
            var rawKey: Data?
            if let wrapped = t.wrapped, !wrapped.isEmpty {
                rawKey = try? ECIES.unwrap(wrappedB64: wrapped,
                                           privPkcs8B64: instance.userPriv)
            }
            // A true fallback, not an else: a bad wrapped blob must not hide
            // an open group the instance key can decrypt.
            if rawKey == nil, let openKey = t.open_key, !openKey.isEmpty {
                // The wrapping key follows the gate: a level-gated group's
                // open_key rides under that tier's key, an ungated one under
                // the instance key (mirrors loadThreads in shell.js).
                let src = (t.open_tier?.isEmpty == false) ? tierGroupKeys[t.open_tier!] : instanceGroupKey
                if let src, let payload = try? src.decryptJSON(OpenKeyPayload.self, blob: openKey) {
                    rawKey = Data(base64urlEncoded: payload.k)
                }
            }
            guard let raw = rawKey else { continue }
            let key = try? GroupKey(rawKey: raw)
            let members = t.members ?? []
            let other = members.first { $0 != myUserId } ?? ""

            // The encrypted name_blob opens ONCE per thread (it used to be
            // decrypted up to four times — appId, isApp, glyph, then title).
            // A self-thread's carries {app, title}; a group's carries {name}.
            var appPayload: AppThreadPayload?
            var groupName: String?
            if let nb = t.name_blob, !nb.isEmpty, let key {
                if t.kind == "self" {
                    appPayload = try? key.decryptJSON(AppThreadPayload.self, blob: nb)
                } else if t.kind != "dm" {
                    groupName = (try? key.decryptJSON(GroupNamePayload.self, blob: nb))?.name
                }
            }
            let app: String? = (appPayload?.app?.isEmpty == false) ? appPayload?.app : nil

            let title: String
            switch t.kind {
            case "self":
                // Apps take their name from the registry catalogue, so renaming
                // an app (e.g. Connected services → Integrations) reaches
                // existing threads too — matching the web, where displayName()
                // also reads the catalog title. Unknown apps keep the stored
                // title; a bare self-thread is "Notes".
                if let app { title = manifests[app]?.title ?? appPayload?.title ?? app.capitalized }
                else { title = "Notes" }
            case "dm":
                // displayLabels: the DM titles by MY name for the person (#577).
                title = (displayLabels[other]?.isEmpty == false) ? displayLabels[other]! : "Someone"
            default:
                if let n = groupName, !n.isEmpty {
                    title = n
                } else {
                    // Unnamed group: title from the other members' names — mirrors
                    // autoGroupTitle in web/static/format.js exactly.
                    let names = members.filter { $0 != myUserId }
                        .compactMap { displayLabels[$0] }.filter { !$0.isEmpty }
                    title = autoGroupTitle(names)
                }
            }

            var preview = ""
            var lastMine = false
            if let lb = t.last_blob, !lb.isEmpty, let key,
               let p = try? key.decryptJSON(MessagePayload.self, blob: lb) {
                // A chat whose latest message is ours isn't unread — sending from
                // any device means we've read it. Old payloads have no uid; fall
                // back to the screen name (mirrors ownMessage in web/static/ui.js).
                if let uid = p.uid, !myUserId.isEmpty {
                    lastMine = uid == myUserId
                } else if let n = p.name, !n.isEmpty {
                    lastMine = n == rosterLabels[myUserId]
                }
                if p.isRenderableChat || p.isReactionEvent || p.isThreadConvertEvent {
                    // displayLabels: my name for them (#577) — the same by-uid
                    // resolution the web's previewText does, so a reaction (or
                    // a conversion) from a device that stamped no screen name
                    // still names its sender instead of "Someone".
                    let actor = p.uid.flatMap { displayLabels[$0] } ?? ""
                    preview = previewText(kind: t.kind, payload: p, mine: lastMine, actor: actor)
                } else {
                    // An APP EVENT (docs/native-apps.md voice surfaces): the
                    // raw payload text is app data, not a sidebar line ("buy
                    // milk" isn't a preview; "James added “buy milk” to the
                    // to-dos" is). Fast path: the chat projection, actor-
                    // prefixed like the web's default chain; the app's own
                    // preview hook answers async through the app host
                    // (fillPreviews) and overrides this.
                    if let proj = ChatFeedModel.renderable(lb, key: key,
                                                           group: t.kind == "group",
                                                           myUserId: myUserId) {
                        let text = proj.text ?? ""
                        if proj.action == true, t.kind != "group" {
                            preview = "\(lastMine ? "You" : (p.name ?? "Someone")) \(text)"
                        } else {
                            preview = text // group action lines carry the actor already
                        }
                    }
                    if let data = try? key.decryptData(blob: lb),
                       let json = String(data: data, encoding: .utf8) {
                        previewQueries.append(PreviewQuery(threadID: t.id, at: t.last_at ?? 0,
                                                           eventJSON: json, you: lastMine))
                    }
                }
            }
            // An app thread with no activity yet shows its blurb instead of a
            // blank, vertically-centred title (the row layout top-aligns the
            // moment there's a subtitle) — same intent as the web sidebar.
            if preview.isEmpty, let app,
               let blurb = manifests[app]?.blurb, !blurb.isEmpty {
                preview = blurb
            }

            // The list chip, mirroring the web's badges: APP for a mini-app
            // thread, AI/BOT for a DM whose other member is a helper
            // (shell.js agentTag: kind "ai" = AI, otherwise BOT).
            var badge: String?
            if app != nil {
                badge = "APP"
            } else if t.kind == "dm",
                      let entry = people.first(where: { $0.user_id == other }),
                      entry.isAgent {
                badge = entry.isAI ? "AI" : "BOT"
            }

            // A thread row's avatar: a group's own photo (thread key) or, for a
            // DM/self chat, the person's profile photo (instance key) — the web
            // list's group→threadAvatarFor, dm/self→avatarFor split. App threads
            // show the app's emoji face instead — a self-thread's member photo
            // (your own) would be wrong there.
            var avatar: AvatarSource?
            if app == nil {
                switch t.kind {
                case "group":
                    if let blob = t.avatar, !blob.isEmpty, let base = instance.baseURL {
                        avatar = AvatarSource(blobID: blob, keyB64: raw.base64urlEncodedString(),
                                              baseURL: base, token: instance.deviceToken)
                    }
                case "self":
                    avatar = memberAvatar(rosterAvatars[myUserId])
                default: // dm
                    avatar = memberAvatar(rosterAvatars[other])
                }
            }

            let lastAt = t.last_at ?? 0
            // Fold the server's read watermark (advanced by ANY of this user's
            // devices) into the local one — reading a chat on the phone clears
            // the dot here too. The raw value rides back in Folded.readMarks;
            // the actual ReadState (UserDefaults) write — forward-only, like the
            // server: a stale local value advances, a newer one this device set
            // stands — happens back on the MAIN ACTOR in refresh(), never here.
            // fold() runs on a detached thread, and UserDefaults is NOT safe
            // against concurrent writes from another thread: a background write
            // racing a main-thread one (e.g. IntegrityMonitor's save) corrupts
            // CFPrefs' internal hash mid-encode → CFBasicHash crash. Keep every
            // UserDefaults write on the main actor. (serverReadMarks is likewise
            // main-actor state.)
            readMarks[t.id] = t.last_read_at ?? 0
            // Park the key + decrypted title for the notification extension: a
            // push's ciphertext is decrypted on-device against this store —
            // plus the NICKNAMED members' names, so banners speak MY names for
            // people (#577). Only overridden names park: for everyone else the
            // payload's own snapshot is fresher than a fold-time roster label.
            let memberNames = Dictionary(uniqueKeysWithValues:
                members.compactMap { m in
                    nicknames[m] != nil ? displayLabels[m].map { (m, $0) } : nil
                })
            SharedThreadKeys.save(threadID: t.id, entry: .init(
                key: raw, title: title, origin: instance.origin, group: t.kind == "group",
                myUid: myUserId, names: memberNames.isEmpty ? nil : memberNames,
                muted: t.muted ?? false))
            rows.append(ChatThread(
                id: t.id,
                kind: t.kind,
                title: title,
                preview: preview,
                lastAt: lastAt,
                unread: Self.isUnread(lastAt: lastAt, lastMine: lastMine,
                                      seen: ReadState.lastSeen(instance: instance.id, thread: t.id),
                                      manualUnreadAt: ReadState.manualUnreadAt(instance: instance.id, thread: t.id)),
                lastMine: lastMine,
                pinned: t.pinned ?? false,
                hidden: t.hidden ?? false,
                dmClosed: t.dm_closed ?? false,
                muted: t.muted,
                members: members,
                threadKeyB64: raw.base64urlEncodedString(),
                avatar: avatar,
                isApp: app != nil,
                appId: app,
                glyph: app.map { manifests[$0]?.glyph ?? "▦" },
                badge: badge,
                // The header's status line: yours on the Notes row, the other
                // member's on a DM; groups/apps carry none (web parity).
                presence: {
                    guard app == nil else { return nil }
                    let uid = t.kind == "self" ? myUserId : (t.kind == "dm" ? other : "")
                    guard !uid.isEmpty else { return nil }
                    return people.first { $0.user_id == uid }?.presence
                }(),
                groupName: groupName,
                visibility: t.visibility,
                openKey: t.open_key,
                openTier: t.open_tier,
                defaultJoin: t.default_join,
                pinOrder: t.pin_order,
                replyTypes: t.reply_types
            ))
        }
        // Pinned chats first, then most-recent activity — mirrors the web list.
        // Closed (hidden) chats stay in the array — ThreadListView drops them from
        // the default view but reveals them in search, so they can be reopened.
        rows.sort(by: order)
        return Folded(instanceKeyB64: instanceKeyB64, tierKeysB64: tierKeysB64, people: people,
                      rosterLabels: rosterLabels, nicknames: nicknames,
                      displayLabels: displayLabels, mutedPeople: mutedPeople,
                      rows: rows, readMarks: readMarks, previewQueries: previewQueries)
    }

    // MARK: - Per-viewer names (#577)

    /// The resolved uid → display-name map (my names winning), for the
    /// webview embed bridge: the page holds no key that could open the
    /// nicknames blob, so the shell hands it names, never key material.
    public func displayLabelMap() -> [String: String] { displayLabels }

    /// The name to show for a member — my name for them, their published
    /// name, then the caller's fallback. The LIVE maps resolve first: between
    /// a setNickname and its refresh the fold-derived cache is one name stale.
    public func displayName(for uid: String) -> String {
        let live = Nicknames.displayName(nicknames[uid], label: rosterLabels[uid])
        if !live.isEmpty { return live }
        return displayLabels[uid] ?? ""
    }

    public func displayName(for entry: RosterEntry) -> String {
        let name = Nicknames.displayName(nicknames[entry.user_id], label: entry.label)
        return name.isEmpty ? entry.label : name
    }

    /// The feed's @mention index (Mentions.swift): matching stays on
    /// PUBLISHED labels — a mention travels as text every member must
    /// resolve, so "@MyNickname" would highlight for no one else — while the
    /// chip shows this viewer's name for them (#577). Your own label indexes
    /// as not-tappable: a self-mention is a plain bold chip, like the web.
    public func currentMentionIndex() -> MentionIndex {
        MentionIndex(entries: roster.map { e in
            .init(label: e.label, uid: e.user_id,
                  display: displayName(for: e),
                  tappable: e.user_id != myUserId)
        })
    }

    /// The web picker's rosterMatches, natively: case-insensitive substring on
    /// the published label OR my nickname for them (displayName), so the filter
    /// finds people by whichever name the picker row shows. An empty query
    /// passes everyone through — the pickers filter unconditionally.
    public func rosterMatches(_ entries: [RosterEntry], _ query: String) -> [RosterEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.label.localizedCaseInsensitiveContains(query)
                || displayName(for: $0).localizedCaseInsensitiveContains(query)
        }
    }

    /// The unacknowledged rename for a member, if any (see Nicknames.renameNotice).
    public func renameNotice(for uid: String) -> (from: String, to: String)? {
        Nicknames.renameNotice(nicknames[uid], label: rosterLabels[uid])
    }

    /// Set (or with "" clear) my name for someone, stamping `seen` with their
    /// current published label so a later rename of theirs prompts me exactly
    /// once. Returns whether the save landed (false = applied locally, op
    /// queued, retried by queueNickRetry / the next refresh — never lost
    /// silently). Mirrors setNickname in web/static/shell.js.
    @discardableResult
    public func setNickname(uid: String, name: String) async -> Bool {
        let entry = name.isEmpty ? nil : NicknameEntry(name: name, seen: rosterLabels[uid] ?? "")
        if let entry { nicknames[uid] = entry } else { nicknames.removeValue(forKey: uid) }
        nicknameOps[uid] = entry
        let ok = await saveNicknames()
        await refresh() // titles/senders/previews re-fold with the new name
        return ok
    }

    /// Acknowledge a rename: keep my name but stop prompting (keep=true), or
    /// drop my name and follow theirs from now on (keep=false).
    @discardableResult
    public func resolveRename(uid: String, keep: Bool) async -> Bool {
        guard let nick = nicknames[uid] else { return true }
        let entry = keep ? NicknameEntry(name: nick.name, seen: rosterLabels[uid] ?? nick.seen) : nil
        if let entry { nicknames[uid] = entry } else { nicknames.removeValue(forKey: uid) }
        nicknameOps[uid] = entry
        let ok = await saveNicknames()
        await refresh()
        return ok
    }

    // Saves are serialized on a task chain — two quick renames must not
    // interleave their read/POST pairs (the web's nickSaveChain, mirrored).
    private var nickSaveChain: Task<Bool, Never>?

    private func saveNicknames() async -> Bool {
        let prev = nickSaveChain
        let task = Task { [weak self] () -> Bool in
            _ = await prev?.value
            guard let self else { return false }
            return await self.saveNicknamesNow()
        }
        nickSaveChain = task
        return await task.value
    }

    /// Read-modify-write with compare-and-swap: re-read the server blob,
    /// replay this device's pending ops on top, seal, store. A version
    /// conflict (another device wrote in between) re-reads and retries; on
    /// failure the ops stay queued and queueNickRetry keeps trying (and every
    /// refresh re-drives it), so a rename is never lost silently. Mirrors
    /// saveNicknamesNow in web/static/shell.js.
    private func saveNicknamesNow() async -> Bool {
        guard let api, !nicknameOps.isEmpty else { return nicknameOps.isEmpty }
        let priv = instance.userPriv
        let pub = instance.userPub
        for _ in 0..<3 {
            guard let (blob, version) = await api.nicknames() else { break }
            let included = nicknameOps
            // The ECIES open + seal are milliseconds-scale P-256 work — off
            // the main actor, like the fold's crypto.
            let sealed = await Task.detached(priority: .userInitiated) { () -> String? in
                var merged: [String: NicknameEntry] = [:]
                if !blob.isEmpty {
                    guard let opened = try? Nicknames.open(blobB64: blob, privPkcs8B64: priv) else {
                        return nil // never overwrite a blob we can't read
                    }
                    merged = opened
                }
                for (uid, entry) in included {
                    if let entry { merged[uid] = entry } else { merged.removeValue(forKey: uid) }
                }
                return try? Nicknames.seal(merged, recipientPubB64: pub)
            }.value
            guard let sealed else { break }
            switch await api.postNicknames(blob: sealed, version: version) {
            case .ok(let v):
                nicknamesVersion = v
                for (uid, entry) in included {
                    if let entry { nicknames[uid] = entry } else { nicknames.removeValue(forKey: uid) }
                }
                // Clear only what this save wrote — an op re-set mid-save stays.
                for (uid, entry) in included where nicknameOps[uid] == entry {
                    nicknameOps.removeValue(forKey: uid)
                }
                return true
            case .conflict:
                continue // fresh read next loop; the replay converges
            case .failed:
                break
            }
            break
        }
        queueNickRetry()
        return false
    }

    // A failed save must not be a silent loss: keep trying while ops are
    // queued (the web's queueNickRetry). One retry in flight at a time.
    private var nickRetryScheduled = false
    private func queueNickRetry(delay: UInt64 = 5) {
        guard !nickRetryScheduled, !nicknameOps.isEmpty else { return }
        nickRetryScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self else { return }
            self.nickRetryScheduled = false
            if !self.nicknameOps.isEmpty, await self.saveNicknames() {
                await self.refresh()
            }
        }
    }

    // MARK: - Reports (#578)

    /// Who a report can be sealed to: roster members holding the admin role,
    /// with a public key to seal to, people only (the web's exact filter in
    /// openReportSheet). Bots never adjudicate reports.
    public var reportableAdmins: [RosterEntry] {
        roster.filter { $0.role == "admin" && !$0.public_key.isEmpty && !$0.isAgent }
    }

    /// POST the sealed report blobs (ReportSheet builds + seals them; the
    /// store just owns the API handle). `blobs` is [{admin_id, blob}].
    public func fileReport(reportedID: String, threadID: String,
                           blobs: [[String: String]]) async -> LChatAPI.ReportResult {
        guard let api else { return .failed }
        return await api.fileReport(reportedID: reportedID, threadID: threadID, blobs: blobs)
    }

    // MARK: - Muted people (#578)

    /// Mute or unmute a person, applying locally at once (the sync is
    /// eventual, like the web's setPersonMuted). Their messages in shared
    /// chats fold to a quiet stub and their pushes go passive; they never
    /// find out, and the server can't read the muted set either. Returns
    /// whether the save landed (false = applied locally, op queued, retried —
    /// never lost silently).
    @discardableResult
    public func setPersonMuted(uid: String, muted on: Bool) async -> Bool {
        guard !uid.isEmpty, uid != myUserId else { return false }
        if on { mutedPeople.insert(uid) } else { mutedPeople.remove(uid) }
        mutedOps[uid] = on
        pushMutedPeople()
        return await savePrefs()
    }

    // The live muted set, fanned out to every consumer that can't observe
    // this store: the parked/live feed models (their stubs re-fold off the
    // published set) and the NSE's shared park. Called whenever the set
    // changes — a local toggle, a save's merge, or a refresh's server copy.
    private func pushMutedPeople() {
        NativeFeedModelCache.shared.updateMutedPeople(instance: instance.id, muted: mutedPeople)
        let origin = instance.origin
        let set = mutedPeople
        Task.detached(priority: .utility) {
            SharedMutedPeople.save(origin: origin, uids: set)
        }
    }

    // Saves are serialized like the nicknames chain — two quick mutes must
    // not interleave their read/POST pairs.
    private var prefsSaveChain: Task<Bool, Never>?

    private func savePrefs() async -> Bool {
        let prev = prefsSaveChain
        let task = Task { [weak self] () -> Bool in
            _ = await prev?.value
            guard let self else { return false }
            return await self.savePrefsNow()
        }
        prefsSaveChain = task
        return await task.value
    }

    /// Read-modify-write with compare-and-swap — saveNicknamesNow's exact
    /// shape over the prefs blob: re-read, replay this device's pending ops,
    /// seal to my own key, POST with the version read. A conflict re-reads
    /// and retries; a failure leaves the ops queued for queuePrefsRetry.
    /// Mirrors saveModPrefsNow in web/static/shell.js.
    private func savePrefsNow() async -> Bool {
        guard let api, !mutedOps.isEmpty else { return mutedOps.isEmpty }
        let priv = instance.userPriv
        let pub = instance.userPub
        for _ in 0..<3 {
            guard let (blob, version) = await api.prefs() else { break }
            let included = mutedOps
            // ECIES open + seal off the main actor, like the nicknames save.
            let built = await Task.detached(priority: .userInitiated) { () -> (sealed: String, merged: Set<String>)? in
                var merged: Set<String> = []
                if !blob.isEmpty {
                    guard let opened = try? ModPrefs.open(blobB64: blob, privPkcs8B64: priv) else {
                        return nil // never overwrite a blob we can't read
                    }
                    merged = opened
                }
                for (uid, on) in included {
                    if on { merged.insert(uid) } else { merged.remove(uid) }
                }
                guard let sealed = try? ModPrefs.seal(merged, recipientPubB64: pub) else { return nil }
                return (sealed, merged)
            }.value
            guard let built else { break }
            switch await api.postPrefs(blob: built.sealed, version: version) {
            case .ok(let v):
                prefsVersion = v
                // Adopt another device's writes too — publishing only a real change.
                if mutedPeople != built.merged { mutedPeople = built.merged }
                // Clear only what this save wrote — an op re-set mid-save stays.
                for (uid, on) in included where mutedOps[uid] == on {
                    mutedOps.removeValue(forKey: uid)
                }
                pushMutedPeople()
                return true
            case .conflict:
                continue // fresh read next loop; the replay converges
            case .failed:
                break
            }
            break
        }
        queuePrefsRetry()
        return false
    }

    // The nicknames retry, mirrored: a failed prefs save keeps trying while
    // ops are queued (and every refresh re-drives it). One retry at a time.
    private var prefsRetryScheduled = false
    private func queuePrefsRetry(delay: UInt64 = 5) {
        guard !prefsRetryScheduled, !mutedOps.isEmpty else { return }
        prefsRetryScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self else { return }
            self.prefsRetryScheduled = false
            if !self.mutedOps.isEmpty {
                _ = await self.savePrefs()
            }
        }
    }

    // MARK: - Blocked people (#578)

    /// Block or unblock a person (the web's setPersonBlocked). The server
    /// records no-new-contact and, on block, closes any existing DM — we
    /// mirror both at once (its dm_closed frame will confirm). Block implies
    /// mute, so their existing messages fold away too; unblocking leaves the
    /// mute AND the closed DM in place — undoing each is its own choice.
    /// Server-first, so a refusal changes nothing locally and the profile
    /// card can say "Couldn't save" honestly.
    @discardableResult
    public func setPersonBlocked(uid: String, on: Bool) async -> Bool {
        guard !uid.isEmpty, uid != myUserId, let api else { return false }
        guard await (on ? api.block(uid: uid) : api.unblock(uid: uid)) else { return false }
        if on {
            blockedPeople.insert(uid)
            // Block implies you stop seeing them — fire-and-forget like the
            // web: the mute applies locally at once inside setPersonMuted;
            // its sealed-prefs save syncs on its own clock.
            Task { await setPersonMuted(uid: uid, muted: true) }
            if let dm = threads.first(where: { $0.kind == "dm" && $0.members.contains(uid) }) {
                setDMClosedLocally(dm.id, true) // the server just closed it; mirror at once
            }
        } else {
            blockedPeople.remove(uid) // the mute stays until they unmute — a separate choice
        }
        return true
    }

    /// Remove a member from the space — or remove AND ban their key from
    /// re-registering (issue #578). Admin only; the profile card gates on
    /// isAdmin as a nicety and the server re-checks the role. Server-first,
    /// then a full refresh so the roster and threads repaint without them.
    @discardableResult
    public func removeFromSpace(uid: String, ban: Bool) async -> Bool {
        guard !uid.isEmpty, uid != myUserId, let api else { return false }
        guard await api.adminRemoveUser(uid: uid, ban: ban) else { return false }
        // Your DM with them (if any) is a husk now — close it like Close
        // chat, so it drops off the list instead of lingering headed by a
        // ghost (matches the web's remove dialog).
        if let dm = threads.first(where: { $0.kind == "dm" && $0.members.contains(uid) }) {
            setHidden(dm, true)
        }
        await refresh()
        return true
    }

    // Pinned chats first, then most-recent activity — mirrors the web list.
    nonisolated public static func order(_ a: ChatThread, _ b: ChatThread) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        if a.pinned, a.pinOrder != b.pinOrder {
            return (a.pinOrder ?? Int.max) < (b.pinOrder ?? Int.max)
        }
        return a.lastAt > b.lastAt
    }

    // Whose presence a row's dot shows: yours on the Notes/self row, the other
    // member's on a DM; groups (and app threads) carry none — matching the web
    // list (shell.js renderThreadList).
    private func presenceUserID(kind: String, members: [String]) -> String? {
        switch kind {
        case "self": return myUserId.isEmpty ? nil : myUserId
        case "dm": return members.first { $0 != myUserId }
        default: return nil
        }
    }

    /// Roster facts for every member of a chat except the viewer — feeds the
    /// filter rules and the "· N online" count (Presence.swift).
    public func memberPresence(of t: ChatThread) -> [MemberPresence] {
        t.members.filter { $0 != myUserId }.map { id in
            let e = roster.first { $0.user_id == id }
            return MemberPresence(agent: e?.isAgent ?? false, presence: e?.presence)
        }
    }

    /// The filter menu's verdict for one chat: its category checkbox must be
    /// on, then "Online only" (when set) must keep it.
    public func passesFilter(_ t: ChatThread, onlineOnly: Bool, people: Bool, bots: Bool, apps: Bool) -> Bool {
        let others = memberPresence(of: t)
        let shown = switch chatCategory(isApp: t.isApp, others: others) {
        case .people: people
        case .bots: bots
        case .apps: apps
        }
        return shown && (!onlineOnly || onlineFilterKeeps(others))
    }

    /// How many PEOPLE in a chat are online right now — the group header's
    /// "· N online" (bots' always-on sockets would say nothing, so they don't
    /// count; the web's paintThreadHeader applies the same rule).
    public func onlinePeopleCount(of t: ChatThread) -> Int {
        memberPresence(of: t).filter { !$0.agent && $0.presence == "online" }.count
    }

    /// Fold one live "presence" frame (uid → online/away/offline) into the
    /// roster and any DM/self row showing that member — the between-refresh
    /// counterpart of the stamp refresh() reads off /api/roster.
    public func applyPresence(userID: String, state: String) {
        // Presence beats repeat the current state constantly — only a real
        // transition is worth an objectWillChange (each publish re-renders
        // the whole chat list and re-evaluates the pushed chat screen, #465).
        if let i = roster.firstIndex(where: { $0.user_id == userID }),
           roster[i].presence != state {
            roster[i].presence = state
        }
        for i in threads.indices where !threads[i].isApp
            && threads[i].presence != state
            && presenceUserID(kind: threads[i].kind, members: threads[i].members) == userID {
            threads[i].presence = state
        }
    }

    /// Pin/unpin yourself Away (POST /api/presence). The server broadcasts the
    /// transition, so our own rows update via applyPresence like anyone else's.
    @discardableResult
    public func setAway(_ away: Bool) async -> Bool {
        await api?.setAway(away) ?? false
    }

    /// The pinned Away flag for the settings toggle (nil = couldn't load).
    public func loadAway() async -> Bool? {
        await api?.away()
    }

    /// Pin or unpin a chat: update locally (re-sorting so it floats/settles), then
    /// tell the server. The flag is per-user and syncs to the user's other devices.
    public func setPinned(_ thread: ChatThread, _ pinned: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }) else { return }
        threads[i].pinned = pinned
        threads[i].pinOrder = pinned ? threads.filter { $0.pinned && $0.id != thread.id }.compactMap(\.pinOrder).max().map { $0 + 1 } : nil
        threads.sort(by: Self.order)
        Task { await api?.setPinned(thread: thread.id, pinned: pinned) }
    }

    /// Save a drop among the displayed pins. The server preserves omitted
    /// pins (for example, hidden chats) and validates current membership.
    public func reorderPinned(_ ids: [String]) async -> LChatAPI.PinOrderResult {
        guard let api, ids.count > 1, Set(ids).count == ids.count,
              ids.allSatisfy({ id in threads.contains { $0.id == id && $0.pinned } }) else { return .failed }
        let result = await api.setPinnedOrder(ids)
        await refresh()
        return result
    }

    /// Mute or unmute a chat: no unread dot, no notifications — the server
    /// skips its pushes while muted, and the flag syncs to the user's other
    /// devices. Optimistic local flip (ordering deliberately unchanged — a
    /// muted chat keeps its place, it just stays quiet), then POST; the
    /// follow-up refresh re-parks the SharedThreadKeys entry so the NSE's
    /// belt-and-braces gate sees the new state without waiting for activity.
    public func setMuted(_ thread: ChatThread, _ muted: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }) else { return }
        threads[i].muted = muted
        let id = thread.id
        Task {
            await api?.setMuted(thread: id, muted: muted)
            await refresh()
        }
    }

    /// Close (hidden=true) or reopen (hidden=false) a chat. ThreadListView hides
    /// closed chats from the default list; the row stays in the store so search can
    /// still surface it. Syncs to the user's other devices via the server flag.
    public func setHidden(_ thread: ChatThread, _ hidden: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }) else { return }
        threads[i].hidden = hidden
        Task { await api?.setHidden(thread: thread.id, hidden: hidden) }
    }

    /// Opening a closed chat reopens it (locally + server) — mirrors the web's
    /// openThread. A no-op for chats that aren't hidden.
    public func reopenIfHidden(_ thread: ChatThread) {
        guard let i = threads.firstIndex(where: { $0.id == thread.id }), threads[i].hidden else { return }
        setHidden(threads[i], false)
    }

    /// Open the DM with someone, creating it on first use — the web's
    /// openOrCreateDM, behind every "Message them" (the profile card, a
    /// tapped @mention). There's exactly one DM per pair, so an existing one
    /// reopens (un-hiding a closed row) rather than spawning a second.
    /// Returns the thread id to navigate to, or nil — the refusal copy
    /// ("They're not accepting messages" when their DM door is closed, #578)
    /// is already in loadError, exactly as createChat leaves it.
    public func openOrCreateDM(uid: String) async -> String? {
        if let dm = threads.first(where: { $0.kind == "dm" && $0.members.contains(uid) }) {
            reopenIfHidden(dm)
            return dm.id
        }
        return await createChat(memberIDs: [uid], groupName: nil)
    }

    // MARK: DM privacy + end conversation (#578)

    /// End a DM for BOTH people (the web's endConversation): it drops off both
    /// lists and the server refuses new messages until someone reopens it.
    /// Optimistic — the row marks closed+hidden immediately (and the parked
    /// feed model swaps its composer for the banner); a refused POST puts
    /// everything back, so a network blip never fakes a mutual close.
    public func endConversation(_ thread: ChatThread) async -> Bool {
        guard thread.kind == "dm", let api else { return false }
        setDMClosedLocally(thread.id, true)
        guard await api.closeDM(thread: thread.id) else {
            setDMClosedLocally(thread.id, false)
            return false
        }
        return true
    }

    /// Reopen an ended DM — for both parties, like ending it. .dmsClosed means
    /// the OTHER side's DM door is shut (their choice wins; admins/bots pass
    /// server-side), so the banner can say so honestly.
    public func reopenDM(_ threadID: String) async -> LChatAPI.ReopenDM {
        guard let api else { return .failed }
        let r = await api.reopenDM(thread: threadID)
        if case .ok = r { setDMClosedLocally(threadID, false) }
        return r
    }

    /// A live dm_closed/dm_reopened frame — either party acted, possibly on
    /// another device. Fold the flag straight into the row like presence (no
    /// refetch; the frame carries the whole change); closing also hides, the
    /// web's WS handler rule.
    public func applyDMClosed(threadID: String, closed: Bool) {
        guard let i = threads.firstIndex(where: { $0.id == threadID }) else { return }
        threads[i].dmClosed = closed
        if closed { threads[i].hidden = true }
    }

    // The shared local fold for our OWN close/reopen: row flag + hidden move
    // together (ending hides for both sides; reopening restores the row), and
    // the parked feed model learns immediately so an open pane swaps its
    // composer/banner without waiting for the echo frame.
    private func setDMClosedLocally(_ threadID: String, _ closed: Bool) {
        if let i = threads.firstIndex(where: { $0.id == threadID }) {
            threads[i].dmClosed = closed
            threads[i].hidden = closed
        }
        NativeFeedModelCache.shared.noteDMClosed(instance: instance.id,
                                                 thread: threadID, closed: closed)
    }

    /// The DM-privacy door for the settings picker ("" / "everyone" /
    /// "nobody"; nil = couldn't load — keep the picker gated, like Away).
    public func loadDMPrivacy() async -> String? {
        await api?.dmPrivacy()
    }

    /// Set who may start a DM with you — "everyone" or "nobody".
    @discardableResult
    public func setDMPrivacy(_ value: String) async -> Bool {
        await api?.setDMPrivacy(value) ?? false
    }

    // Start a chat with the given other members (empty = a "Notes" self thread, one =
    // DM, more = group). Generates a fresh thread key, wraps it to every member
    // MARK: Open groups (community)

    /// The community directory, decrypted: every open group with its name and
    /// whether we're already in it. nil means the instance key hasn't reached
    /// this device yet (the same key-pending state the web's Discover shows);
    /// rows whose open_key won't decrypt are dropped — they'd be unjoinable.
    /// Mirrors showDiscover in web/static/shell.js.
    public func discoverGroups() async -> [DiscoverGroup]? {
        guard let api else { return [] }
        let rows = await api.openThreads()
        if rows.isEmpty { return [] }
        guard let ikB64 = instanceKeyB64, let ik = try? GroupKey(base64url: ikB64) else { return nil }
        var out: [DiscoverGroup] = []
        for row in rows {
            // Three states, mirroring the web's showDiscover: joinable (we can
            // decrypt), locked to another access level (the name STAYS sealed —
            // that's the feature, an honest lock), or ours with the level key
            // still on its way to this device.
            let gate = row.open_tier ?? ""
            let tierName = row.tier_name ?? ""
            let joined = row.joined ?? false
            // Joined always wins: membership IS access, so a member of a
            // gated group they've since left the level of still gets Open.
            if !joined && !gate.isEmpty && !(row.eligible ?? false) {
                out.append(DiscoverGroup(id: row.id,
                                         title: tierName.isEmpty ? "A limited group" : "A group for \(tierName)",
                                         memberCount: row.member_count ?? 0,
                                         joined: false, defaultJoin: false,
                                         locked: true, tierName: tierName))
                continue
            }
            let srcB64 = gate.isEmpty ? ikB64 : tierKeysB64[gate]
            guard let srcB64, let src = try? GroupKey(base64url: srcB64) else {
                out.append(DiscoverGroup(id: row.id,
                                         title: tierName.isEmpty ? "Open group" : "A \(tierName) group",
                                         memberCount: row.member_count ?? 0,
                                         joined: joined, defaultJoin: false,
                                         keyPending: !joined, tierName: tierName))
                continue
            }
            guard let payload = try? src.decryptJSON(OpenKeyPayload.self, blob: row.open_key),
                  let raw = Data(base64urlEncoded: payload.k),
                  let key = try? GroupKey(rawKey: raw) else {
                if joined {
                    // Undecryptable but ours: keep the row navigable.
                    out.append(DiscoverGroup(id: row.id,
                                             title: tierName.isEmpty ? "Open group" : "A group for \(tierName)",
                                             memberCount: row.member_count ?? 0,
                                             joined: true, defaultJoin: false, tierName: tierName))
                }
                continue
            }
            var title = "Open group"
            if let nb = row.name_blob, !nb.isEmpty,
               let n = (try? key.decryptJSON(GroupNamePayload.self, blob: nb))?.name, !n.isEmpty {
                title = n
            }
            out.append(DiscoverGroup(id: row.id, title: title,
                                     memberCount: row.member_count ?? 0,
                                     joined: row.joined ?? false,
                                     defaultJoin: row.default_join ?? false,
                                     tierName: tierName))
        }
        return out
    }

    /// Self-serve join an open group, then refresh so the thread appears in
    /// the list (its key rides open_key — the fold unwraps it via the instance
    /// key; no key material moves at join time). False on refusal, e.g. the
    /// group was closed while the sheet was up.
    public func joinOpenGroup(_ id: String) async -> Bool {
        guard let api else { return false }
        guard await api.joinThread(id) else { return false }
        await refresh()
        return true
    }

    // MARK: Paid access levels (member side)

    /// Fetch the access levels fresh (price + this member's subscription state)
    /// for the Membership view — bypasses the cached `tiers` snapshot so the
    /// sheet always shows current status after a change.
    public func membershipTiers() async -> [TierRow] {
        guard let api else { return [] }
        return await api.tiers()
    }

    /// Start checkout for a sellable level. .url → send the member to the
    /// hosted page; entitlement (and the level key) arrive via the webhook.
    public func subscribeTier(_ id: String) async -> LChatAPI.BillingResult {
        guard let api else { return .failed }
        return await api.subscribeTier(id)
    }

    /// Switch a subscription to another level in place (prorated). Refreshes on
    /// success so the new level's key can be picked up.
    public func changeTier(from: String, to: String) async -> LChatAPI.BillingResult {
        guard let api else { return .failed }
        let r = await api.changeTier(from: from, to: to)
        if case .ok = r { await refresh() }
        return r
    }

    /// Cancel at period end — access stays until the paid period runs out.
    public func cancelTierSub(_ id: String) async -> LChatAPI.BillingResult {
        guard let api else { return .failed }
        let r = await api.cancelTierSub(id)
        if case .ok = r { await refresh() }
        return r
    }

    /// Resume an ending subscription (un-cancel the same sub, no new charge).
    public func resumeTier(_ id: String) async -> LChatAPI.BillingResult {
        guard let api else { return .failed }
        let r = await api.resumeTier(id)
        if case .ok = r { await refresh() }
        return r
    }

    /// Open the Stripe billing portal for this level's subscription.
    public func tierPortal(_ id: String) async -> LChatAPI.BillingResult {
        guard let api else { return .failed }
        return await api.tierPortal(id)
    }

    // (including us) via ECIES, encrypts the group name, and creates the thread; the
    // server dedupes DMs. Returns the thread id (refreshing the list), or nil on error.
    // `group` = the caller's explicit intent (the group flow was used) — the
    // web's createThread(opts.group) rule, so a one-other-person group is a
    // real kind:"group" (its name and shared apps stick), never a deduped DM.
    // `apps` (groups only) seeds the new group's shared apps: one encrypted
    // groupapps.add event each, posted into the fresh log exactly as the web's
    // ⋮ → Add apps emits them — so every member (web included) folds the same list.
    // `openGroup` makes a community group: the thread key is additionally
    // encrypted under the instance key (open_key) so any member can discover
    // and self-join — requires the instance key to have reached this device.
    public func createChat(memberIDs others: [String], groupName: String?,
                           group: Bool = false, apps: [String] = [],
                           openGroup: Bool = false) async -> String? {
        guard let api, !myUserId.isEmpty else {
            loadError = "Couldn't determine your identity yet — try again in a moment."
            return nil
        }
        if openGroup && instanceKeyB64 == nil {
            loadError = "Your key hasn't arrived yet — try again in a moment."
            return nil
        }
        var ids = Set(others)
        ids.insert(myUserId)

        // Public keys for everyone in the thread (ourselves from the instance keypair).
        var pubs = [myUserId: instance.userPub]
        for e in roster where ids.contains(e.user_id) { pubs[e.user_id] = e.public_key }
        // An invited person who hasn't opened their invite yet has NO keypair
        // (an empty public_key on the roster) — there's no lock to wrap the
        // chat key to. Say who, plainly, instead of failing on the wrap below.
        let notJoined = ids.filter { (pubs[$0] ?? "").isEmpty && $0 != myUserId }
        guard notJoined.isEmpty else {
            let names = notJoined
                .compactMap { id in roster.first(where: { $0.user_id == id })?.label }
                .filter { !$0.isEmpty }
                .sorted()
            loadError = names.isEmpty
                ? "They haven't joined yet — you can chat once they open their invite."
                : "\(names.joined(separator: ", ")) \(names.count == 1 ? "hasn't" : "haven't") joined yet — you can chat once they open their invite."
            return nil
        }
        guard ids.allSatisfy({ pubs[$0] != nil }) else {
            loadError = "Couldn't find a key for everyone selected."
            return nil
        }

        let kind = ThreadStore.threadKind(others: others, group: group)
        let name = groupName?.trimmingCharacters(in: .whitespaces)
        let memberIDs = ids
        let memberPubs = pubs
        let seedApps = kind == "group" ? apps : []
        // Apps gating content behind an openEvent (board) get it fired right
        // after their add, like the web's installGroupApp — captured on the
        // main actor (the registry is MainActor state; the build is detached).
        let openEvents = Dictionary(uniqueKeysWithValues: seedApps.compactMap { app in
            (registry.manifest(app)?.openEvent).flatMap { $0.isEmpty ? nil : (app, $0) }
        })
        let screenName = instance.screenName
        let uid = myUserId
        let openIKB64 = (openGroup && kind == "group") ? instanceKeyB64 : nil
        // Key generation, the name encrypt, one ECDH wrap PER MEMBER and the
        // seed-app event encrypts — a big group is many milliseconds; all of
        // it happens off main.
        let built: (nameBlob: String, members: [[String: String]], appBlobs: [String], openKey: String)? =
            await Task.detached(priority: .userInitiated) {
                let raw = ECIES.randomAESKey()
                let key = try? GroupKey(rawKey: raw)
                var nameBlob = ""
                if kind == "group", let n = name, !n.isEmpty, let key {
                    nameBlob = (try? key.encryptJSON(["name": n])) ?? ""
                }
                // The open_key blob: {k: <thread key>} under the instance key —
                // the same shape the web's createThread writes.
                var openKey = ""
                if let ikB64 = openIKB64, let ik = try? GroupKey(base64url: ikB64) {
                    openKey = (try? ik.encryptJSON(["k": raw.base64urlEncodedString()])) ?? ""
                }
                if openIKB64 != nil && openKey.isEmpty { return nil }
                var members: [[String: String]] = []
                for id in memberIDs {
                    guard let pub = memberPubs[id],
                          let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: pub)
                    else { return nil }
                    members.append(["user_id": id, "wrapped": wrapped])
                }
                // The web's emit envelope around {type:"groupapps.add", app}:
                // stamped with name, ts (ms) and uid so every client folds and
                // attributes it identically.
                var appBlobs: [String] = []
                if let key {
                    let ts = Int64(Date().timeIntervalSince1970 * 1000)
                    for app in seedApps {
                        var payload: [String: Any] = ["type": "groupapps.add", "app": app,
                                                      "name": screenName, "ts": ts]
                        if !uid.isEmpty { payload["uid"] = uid }
                        if let data = try? JSONSerialization.data(withJSONObject: payload),
                           let blob = try? key.encryptBytes(data).base64urlEncodedString() {
                            appBlobs.append(blob)
                        }
                        if let ev = openEvents[app] {
                            var open: [String: Any] = ["type": ev, "name": screenName, "ts": ts]
                            if !uid.isEmpty { open["uid"] = uid }
                            if let data = try? JSONSerialization.data(withJSONObject: open),
                               let blob = try? key.encryptBytes(data).base64urlEncodedString() {
                                appBlobs.append(blob)
                            }
                        }
                    }
                }
                return (nameBlob, members, appBlobs, openKey)
            }.value
        guard let built else {
            loadError = "Couldn't wrap the chat key."
            return nil
        }

        let tid: String
        switch await api.createThread(kind: kind, nameBlob: built.nameBlob,
                                      members: built.members, openKey: built.openKey) {
        case .success(let id):
            tid = id
        case .failure(.dmsClosed):
            // Their DM door is shut (issue #578) — honest copy, inline where
            // the picker already shows loadError, not a generic failure.
            loadError = "They're not accepting messages"
            return nil
        case .failure:
            loadError = "Couldn't start the chat. Try again."
            return nil
        }
        // Seed the shared apps into the fresh log BEFORE anyone opens it, so
        // the first open already folds them. Best-effort: a lost event just
        // means adding the app again from the group's menu.
        for blob in built.appBlobs {
            await api.postMessage(thread: tid, blob: blob)
        }
        await refresh()
        return tid
    }

    /// App-level tap for a chat being marked read. The core stays
    /// platform-neutral: iOS points this at PushManager.clearDelivered (so
    /// reading a chat clears its delivered notifications, PR #260); the Mac
    /// has no per-thread notification-centre entries yet.
    public static var onMarkRead: ((String) -> Void)?

    /// Debug tap: a refresh flipped a row's unread state (old row, new row).
    /// Wired by the Mac's Debug-build event windows (ThreadDebug.swift);
    /// nil everywhere else. Called on the main actor.
    public static var debugUnreadChanged: ((SavedInstance, ChatThread, ChatThread) -> Void)?

    // The server's last-known read watermark per thread, so markRead only POSTs
    // when it actually advances the synced mark (opening an already-read chat,
    // or a refresh-tail re-mark, stays a local no-op).
    private var serverReadMarks: [String: Int64] = [:]

    // The one unread rule, shared by refresh() and applyReadFrame(): someone
    // else's message newer than the watermark — or an explicit device-local
    // mark-as-unread of exactly the current newest message (a newer arrival or
    // the watermark passing it retires the manual flag naturally). The manual
    // clause needs a real flag (> 0): 0 means "none", and a thread with no
    // messages has lastAt 0 too, so a bare == made every EMPTY thread read as
    // unread on every refresh — the App Studio phantom-dot bug (opening
    // cleared the dot in place; the next refresh recomputed it back on).
    nonisolated static func isUnread(lastAt: Int64, lastMine: Bool, seen: Int64, manualUnreadAt: Int64) -> Bool {
        !lastMine && (lastAt > seen || (manualUnreadAt > 0 && manualUnreadAt == lastAt))
    }

    /// Clear a thread's unread state once it's opened — locally, and via the
    /// server to the user's other devices ("read here, read everywhere").
    public func markRead(_ thread: ChatThread) {
        ReadState.setManualUnread(instance: instance.id, thread: thread.id, at: 0)
        ReadState.setLastSeen(instance: instance.id, thread: thread.id, at: thread.lastAt)
        // Publish only a real flip — markRead re-fires on every arrival while
        // the chat is open and on every open of an already-read chat (#465).
        if let i = threads.firstIndex(where: { $0.id == thread.id }), threads[i].unread {
            threads[i].unread = false
        }
        Self.onMarkRead?(thread.id)
        if thread.lastAt > (serverReadMarks[thread.id] ?? 0) {
            serverReadMarks[thread.id] = thread.lastAt
            let (tid, at) = (thread.id, thread.lastAt)
            Task { await api?.setRead(thread: tid, lastReadAt: at) }
        }
    }

    /// markRead's toggle partner: flag the newest message as deliberately
    /// unread again. Device-local by design — the server mark is forward-only
    /// (and the web has no mark-unread), so the flag lives beside the watermark
    /// rather than in it and survives the server fold on refresh.
    public func markUnread(_ thread: ChatThread) {
        ReadState.setManualUnread(instance: instance.id, thread: thread.id, at: thread.lastAt)
        if let i = threads.firstIndex(where: { $0.id == thread.id }) { threads[i].unread = true }
    }

    /// A "read" frame — this user's watermark advanced on another of their
    /// devices (the server routes these to the owner's connections only). Fold
    /// it in and clear the row's dot if the mark covers the newest message.
    public func applyReadFrame(threadID: String, lastReadAt: Int64) {
        serverReadMarks[threadID] = max(serverReadMarks[threadID] ?? 0, lastReadAt)
        if lastReadAt > ReadState.lastSeen(instance: instance.id, thread: threadID) {
            ReadState.setLastSeen(instance: instance.id, thread: threadID, at: lastReadAt)
        }
        guard let i = threads.firstIndex(where: { $0.id == threadID }),
              threads[i].unread, threads[i].lastAt <= lastReadAt else { return }
        // Reading it anywhere trumps a manual unread left on this device.
        ReadState.setManualUnread(instance: instance.id, thread: threadID, at: 0)
        threads[i].unread = false
    }

    // App titles, glyphs, and no-activity blurbs all come from the registry
    // catalogue now (AppRegistry — the seed generated from the web apps by
    // tools/gen-app-catalog.mjs, superseded by live appCatalog() reports),
    // so nothing here needs keeping in sync per app anymore. The former
    // appTitles / appGlyphs / appDescriptions / personalApps tables collapsed
    // into registry reads (docs/native-apps.md phase 2).

    /// Add people to a group: wrap the EXISTING thread key to each newcomer's
    /// public key and register them (mirrors the web's member sheet). Returns
    /// the ids actually added.
    public func addMembers(_ thread: ChatThread, userIDs: [String]) async -> [String] {
        guard let api, let raw = Data(base64urlEncoded: thread.threadKeyB64) else { return [] }
        let pubs = Dictionary(roster.map { ($0.user_id, $0.public_key) },
                              uniquingKeysWith: { a, _ in a })
        // All the ECDH wraps in one detached hop; only the registration calls
        // run up here.
        let wraps: [(id: String, wrapped: String)] =
            await Task.detached(priority: .userInitiated) {
                userIDs.compactMap { id in
                    guard let pub = pubs[id],
                          let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: pub)
                    else { return nil }
                    return (id, wrapped)
                }
            }.value
        var added: [String] = []
        for w in wraps {
            guard await api.addMember(thread: thread.id, userID: w.id, wrapped: w.wrapped)
            else { continue }
            added.append(w.id)
        }
        if !added.isEmpty { await refresh() }
        return added
    }

    /// Invite a brand-new person straight into a DM (the web's inviteSomeone):
    /// generate the DM key, wrap it to US (so we hold it) and to the invite
    /// secret (so the joiner recovers it); the server stores only blobs. The
    /// secret rides ONLY in the returned link's #fragment.
    public func inviteSomeone(name: String) async -> (link: String?, error: String?) {
        guard let api else { return (nil, "not connected") }
        guard let ikB64 = instanceKeyB64, let ik = try? GroupKey(base64url: ikB64) else {
            return (nil, "still setting up — try again in a moment")
        }
        let t = InviteCrypto.randomSecret()
        let userPub = instance.userPub
        // Key derivation + two wraps + two encrypts, off main.
        let built: (id: String, wrapped: String, selfWrapped: String,
                    labelBlob: String, claimHash: String)? =
            await Task.detached(priority: .userInitiated) {
                let raw = ECIES.randomAESKey()
                let b64 = raw.base64urlEncodedString()
                guard let derived = try? InviteCrypto.derive(t),
                      let selfWrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: userPub),
                      // The suggested name rides the sealed payload too, so a
                      // short link's fragment can be just e1.<T> (shell.js
                      // dmInvitePayload; docs/short-links.md).
                      let wrapped = try? derived.wrapKey.encryptJSON(
                          name.isEmpty ? ["threadKey": b64] : ["threadKey": b64, "name": String(name.prefix(64))]),
                      let labelBlob = try? ik.encryptJSON(name) else { return nil }
                return (derived.id, wrapped, selfWrapped, labelBlob, derived.claimHash)
            }.value
        guard let built else { return (nil, "couldn't build the invite") }
        let r = await api.createUserInvite(labelBlob: built.labelBlob, id: built.id,
                                           wrapped: built.wrapped, selfWrapped: built.selfWrapped,
                                           claimHash: built.claimHash)
        guard r.threadID != nil else { return (nil, r.error) }
        // Key transparency (#573): stash the T-derived bind key against the
        // invitee's user id. Once they join and publish a key, verifyInviteBindings
        // confirms the roster key is the one THEY published, not a substitute.
        if let uid = r.userID, let bindKey = try? InviteCrypto.derive(t).bindKey {
            rememberInviteBindKey(uid: uid, bindKey: bindKey)
        }
        await refresh()
        let link = buildInviteLink(origin: instance.origin, shortLinks: await api.shortLinksLive(),
                                   t: t, name: name, hintsSealed: true)
        return (link, nil)
    }

    // ---- key transparency: verify-before-wrap (advisory, #573) ----------------
    // The inviter is the one member who holds T for a joiner, so only they can
    // check the bind-MAC. We stash each invitee's bind key at invite time, and
    // once they've joined + published a key, confirm the roster key is the one
    // THEY published. Advisory (Paul's call): a mismatch records an integrity
    // alert (raising the banner), never blocks. A verified binding stays stashed
    // and re-checks every roster load (a later substitution at a new wrap is
    // caught too, not just the join window). A pre-KT member with no bind-MAC is
    // "unverified", not a failure.
    private var inviteBindsKey: String { "lchat_invite_binds_" + instance.id }
    private func loadInviteBinds() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: inviteBindsKey) as? [String: String]) ?? [:]
    }
    private func rememberInviteBindKey(uid: String, bindKey: String) {
        var m = loadInviteBinds()
        m[uid] = bindKey
        UserDefaults.standard.set(m, forKey: inviteBindsKey)
    }
    private func verifyInviteBindings() {
        var m = loadInviteBinds()
        guard !m.isEmpty else { return }
        let monitor = NativeFeedModelCache.shared.integrityMonitor(for: instance)
        var next: [String: String] = [:]
        for (uid, bindKey) in m {
            guard let e = roster.first(where: { $0.user_id == uid }) else { continue } // gone → drop
            next[uid] = bindKey // keep + re-check every load
            if e.public_key.isEmpty { continue } // not keyed yet
            guard let mac = e.bind_mac, !mac.isEmpty else { continue } // pre-KT: unverifiable, not a failure
            if !InviteCrypto.verifyBindMac(bindKeyB64: bindKey, pubB64: e.public_key, macB64: mac) {
                monitor.recordAlert(kind: "key-substitution", key: uidToAlertKey(uid))
            }
        }
        if next.count != m.count { UserDefaults.standard.set(next, forKey: inviteBindsKey) }
        m = next
    }
    // The alert dedup discriminator is an Int64; hash the uid stably into one.
    private func uidToAlertKey(_ uid: String) -> Int64 {
        var h: UInt64 = 1469598103934665603
        for b in uid.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return Int64(bitPattern: h)
    }

    /// How a screen-name change landed: published to everyone, queued for the
    /// moment the instance key arrives, or failed outright. `queued` is a
    /// success the UI should say honestly ("shows for everyone shortly"), not
    /// silently misreport as published (#1376).
    public enum SetNameOutcome { case published, queued, failed }

    /// Change your display name across the instance: encrypted under the
    /// instance key (the web's publishMyLabel). Callers should also persist
    /// the new name into the SavedInstance so outgoing payloads carry it.
    /// While the key hasn't reached this device (a fresh joiner whose grant
    /// is still in flight) the name PARKS instead of silently failing — the
    /// refresh that unwraps the granted key publishes it (#1376).
    @discardableResult
    public func setScreenName(_ name: String) async -> SetNameOutcome {
        guard let api else { return .failed }
        guard let ikB64 = instanceKeyB64 else {
            PendingLabel.park(name, instanceID: instance.id)
            await api.nudgeInstanceKey() // hurry the grant along
            return .queued
        }
        guard await publishLabel(name, ikB64: ikB64) else { return .failed }
        // A name parked in an earlier keyless moment is superseded — it must
        // not overwrite this one when the key arrives.
        PendingLabel.clear(instanceID: instance.id)
        await refresh()
        return .published
    }

    /// The web's About you field: a JSON string sealed with the space key.
    /// Empty clears the server blob; absence of a key never clears a profile.
    public func setProfileAbout(_ text: String) async -> Bool {
        guard let api, let keyB64 = instanceKeyB64 else { return false }
        let value = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))
        let blob = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let key = try? GroupKey(base64url: keyB64) else { return nil }
            return value.isEmpty ? "" : try? key.encryptJSON(value)
        }.value
        guard let blob, await api.postDescription(blob: blob) else { return false }
        await refresh()
        return true
    }

    public func setProfileTierShown(_ id: String, shown: Bool) async -> Bool {
        await api?.setTierShown(id, shown: shown) ?? false
    }

    /// How a profile-photo change landed. `needsKey` is the fresh-joiner case:
    /// the instance-key grant is still in flight, so nothing can be sealed for
    /// the space yet. The UI says so and the member retries — being told it
    /// worked when it didn't is the failure this enum exists to prevent, and
    /// the twin of the welcome flow's honest "nokey" branch.
    public enum SetPhotoOutcome { case published, needsKey, tooBig, failed }

    /// Set your profile photo across the instance — the native twin of the
    /// web's uploadAvatar (#1522). The image is downscaled and re-encoded
    /// first, which also strips EXIF/GPS, then sealed under the INSTANCE key
    /// (a profile photo is all-members content, not per-thread), uploaded as
    /// an opaque blob, and pointed at by /api/avatar. `alt` is the photo's
    /// description and rides encrypted beside it, like the screen name.
    ///
    /// Unlike a name, nothing is parked when the key is missing: parking a
    /// photo would mean stashing image bytes on disk to publish later, and an
    /// honest "not yet, try again in a moment" costs the member one tap.
    @discardableResult
    public func setProfilePhoto(_ imageData: Data, alt: String = "") async -> SetPhotoOutcome {
        guard let api else { return .failed }
        guard let ikB64 = instanceKeyB64 else {
            await api.nudgeInstanceKey() // hurry the grant along
            return .needsKey
        }
        // Downscale + seal off the main thread: a 12MP camera-roll shot is
        // several hundred milliseconds of work on the way in. 400px is the
        // web's avatar bound (uploadAvatar), so both surfaces store the same
        // thing and neither ships a camera original to every member.
        let prepared = await Task.detached(priority: .userInitiated) { () -> (sealed: Data, plain: Int)? in
            guard let processed = processImage(imageData, maxDim: 400),
                  let ik = try? GroupKey(base64url: ikB64),
                  let sealed = try? ik.encryptBytes(processed.bytes) else { return nil }
            return (sealed, processed.bytes.count)
        }.value
        guard let prepared else { return .failed }
        // Measured on the plaintext, exactly as web and the attachment path do.
        guard prepared.plain <= maxUploadBytes else { return .tooBig }
        guard let blobID = await api.uploadBlob(prepared.sealed) else { return .failed }
        let altBlob = await Task.detached(priority: .userInitiated) { () -> String in
            // Capped so the base64 blob stays well under the server's 4096
            // limit — over it the avatar POST 400s (and once did so silently).
            let trimmed = String(alt.prefix(280))
            guard !trimmed.isEmpty, let ik = try? GroupKey(base64url: ikB64),
                  let blob = try? ik.encryptJSON(trimmed) else { return "" }
            return blob
        }.value
        guard await api.postAvatar(blobID: blobID, altBlob: altBlob) else { return .failed }
        await refresh()
        return .published
    }

    public func removeProfilePhoto() async -> Bool {
        guard let api, await api.postAvatar(blobID: "", altBlob: "") else { return false }
        await refresh()
        // Keep the confirmed removal visible even if the refresh failed.
        if let index = roster.firstIndex(where: { $0.user_id == myUserId }) {
            roster[index].avatar = nil
            roster[index].avatar_alt_blob = nil
            roster[index].avatarAlt = nil
        }
        return true
    }

    public func removeGroupPhoto(_ thread: ChatThread) async -> Bool {
        guard thread.kind == "group", let api,
              await api.setThreadAvatar(thread: thread.id, blobID: "") else { return false }
        await refresh()
        if let index = threads.firstIndex(where: { $0.id == thread.id }) {
            threads[index].avatar = nil
        }
        return true
    }

    // The label post itself (crypto off main): true only when the server took
    // the blob. Shared by setScreenName and the parked-name publish above.
    private func publishLabel(_ name: String, ikB64: String) async -> Bool {
        guard let api else { return false }
        let blob = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let ik = try? GroupKey(base64url: ikB64) else { return nil }
            return try? ik.encryptJSON(name)
        }.value
        guard let blob else { return false }
        return await api.postLabel(labelBlob: blob)
    }

    // ---- keyless self-heal (#1376) -------------------------------------------
    // The web nudges persistently (shell.js setupInstanceKey: on boot, on
    // focus, and every ~60s) because the first holder to see a nudge may come
    // online long after the join. Natively, refresh() already refires on
    // foregrounding and socket activity; this loop covers the idle stretches
    // in between, polling briefly after each nudge so a grant lands within
    // seconds of a holder answering.
    private var keylessNudge: Task<Void, Never>?

    private func updateKeylessNudge(keyExists: Bool) {
        guard instanceKeyB64 == nil, keyExists else {
            keylessNudge?.cancel()
            keylessNudge = nil
            return
        }
        guard keylessNudge == nil, let api else { return }
        keylessNudge = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await api.nudgeInstanceKey()
                for _ in 0..<8 { // ~20s of quick polls, then back off
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled || self == nil { return }
                    if await api.instanceKeyWrapped() != nil {
                        self?.keylessNudge = nil
                        await self?.refresh() // unwraps the key, folds labels, publishes any parked name
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 40_000_000_000) // the web's ~60s cadence
            }
        }
    }

    deinit { keylessNudge?.cancel() }

    /// A member without the instance key asked for it (an instance_key_nudge
    /// frame) — the holder side of the self-heal, mirroring shell.js: never
    /// wrap to a key handed to us in a raw frame (a compromised server could
    /// forge one and harvest members' names/photos); re-fetch the roster and
    /// wrap only to the public key the server has PUBLISHED for that user.
    /// An unseen/forged nudge is simply ignored — the joiner re-nudges.
    public func handleInstanceKeyNudge(userID: String) {
        guard let api, let ikB64 = instanceKeyB64, !userID.isEmpty else { return }
        Task { [weak self] in
            let people = await api.roster()
            guard let target = people.first(where: { $0.user_id == userID && !$0.public_key.isEmpty }),
                  let raw = Data(base64urlEncoded: ikB64) else { return }
            let pub = target.public_key
            let wrapped = await Task.detached(priority: .userInitiated) {
                try? ECIES.wrap(rawKey: raw, recipientPubB64: pub)
            }.value
            guard let wrapped else { return }
            if await api.grantInstanceKey([["user_id": userID, "wrapped": wrapped]]) {
                await self?.refresh() // the joiner may be new to our roster too
            }
        }
    }

    /// Rename a group (encrypted under its own thread key, like the web).
    @discardableResult
    public func renameGroup(_ thread: ChatThread, to name: String) async -> Bool {
        guard let api, let raw = Data(base64urlEncoded: thread.threadKeyB64) else { return false }
        let blob = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let key = try? GroupKey(rawKey: raw) else { return nil }
            return name.isEmpty ? "" : try? key.encryptJSON(["name": name])
        }.value
        guard let blob else { return false }
        let ok = await api.setThreadName(thread: thread.id, nameBlob: blob)
        if ok { await refresh() }
        return ok
    }

    public func leaveGroup(_ thread: ChatThread) async -> Bool {
        guard thread.kind == "group", let api else { return false }
        // Like the web, announce before membership is removed. REST confirms
        // storage before /leave; a failed cosmetic announcement must not block leaving.
        let keyB64 = thread.threadKeyB64
        let name = instance.screenName.isEmpty ? "New member" : instance.screenName
        let uid = myUserId
        let blob = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let key = try? GroupKey(base64url: keyB64) else { return nil }
            struct Announcement: Encodable {
                let name: String
                let uid: String
                let text: String
                let left = true
                let action = true
                let ts: Int64
            }
            return try? key.encryptJSON(Announcement(name: name, uid: uid,
                text: "\(name) left", ts: Int64(Date().timeIntervalSince1970 * 1000)))
        }.value
        if let blob { _ = await api.postMessage(thread: thread.id, blob: blob) }
        guard await api.leaveThread(thread: thread.id) else { return false }
        // Drain any refresh that fetched before the leave, then remove locally
        // even if the follow-up fetch failed (or this was the last chat).
        await refresh()
        threads.removeAll { $0.id == thread.id }
        NativeFeedModelCache.shared.remove(instance: instance.id, thread: thread.id)
        ComposerDraftStore.shared.remove(instance: instance.id, thread: thread.id)
        await MessageStore.shared.clear(instance: instance.id, thread: thread.id)
        let rows = threads
        let origin = instance.origin
        let spaceName = instanceName
        await Task.detached(priority: .utility) {
            ThreadListSnapshot.save(origin: origin, name: spaceName, rows: rows)
        }.value
        return true
    }

    public func canEditGroupVisibility(_ thread: ChatThread) -> Bool {
        thread.openKey?.isEmpty == false ||
            (instanceKeyB64 != nil && !thread.threadKeyB64.isEmpty)
    }

    public func groupAccessLevelName(_ thread: ChatThread) -> String? {
        guard let id = thread.openTier, !id.isEmpty else { return nil }
        return tiers.first { $0.id == id }?.name ?? "this access level"
    }

    /// First opening wraps the group key; reopening preserves the server's
    /// original key and access-level gate, even without a local wrapping key.
    public func setGroupOpen(_ thread: ChatThread, open: Bool) async -> Bool {
        guard thread.kind == "group", let api else { return false }
        var openKey: String?
        if open && thread.openKey?.isEmpty != false {
            guard let ikB64 = instanceKeyB64 else { return false }
            let keyB64 = thread.threadKeyB64
            openKey = await Task.detached(priority: .userInitiated) {
                guard let key = try? GroupKey(base64url: ikB64) else { return nil as String? }
                return try? key.encryptJSON(["k": keyB64])
            }.value
            guard openKey != nil else { return false }
        }
        let ok = await api.setThreadVisibility(thread: thread.id, open: open,
                                               openKey: openKey, openTier: thread.openTier)
        if ok { await refresh() }
        return ok
    }

    public func setGroupReplyTypes(_ thread: ChatThread, replyTypes: GroupReplyTypes) async -> Bool {
        guard isAdmin, thread.kind == "group", let api,
              await api.setThreadReplyTypes(thread: thread.id, replyTypes: replyTypes) else { return false }
        await refresh()
        if let i = threads.firstIndex(where: { $0.id == thread.id }) {
            threads[i].replyTypes = replyTypes.rawValue
        }
        return true
    }

    public func setGroupDefaultJoin(_ thread: ChatThread, enabled: Bool) async -> Bool {
        guard thread.kind == "group", isAdmin, let api else { return false }
        let ok = await api.setThreadDefaultJoin(thread: thread.id, enabled: enabled)
        if ok { await refresh() }
        return ok
    }

    public func setGroupPhoto(_ thread: ChatThread, imageData: Data) async -> SetPhotoOutcome {
        guard thread.kind == "group", let api else { return .failed }
        let keyB64 = thread.threadKeyB64
        let prepared = await Task.detached(priority: .userInitiated) { () -> (sealed: Data, plain: Int)? in
            guard let processed = processImage(imageData, maxDim: 400),
                  let key = try? GroupKey(base64url: keyB64),
                  let sealed = try? key.encryptBytes(processed.bytes) else { return nil }
            return (sealed, processed.bytes.count)
        }.value
        guard let prepared else { return .failed }
        guard prepared.plain <= maxUploadBytes else { return .tooBig }
        guard let blobID = await api.uploadBlob(prepared.sealed),
              await api.setThreadAvatar(thread: thread.id, blobID: blobID) else { return .failed }
        await refresh()
        return .published
    }

    /// The user's personal thread for a mini-app, created on first use —
    /// mirrors shell.js createAppThread: a `self` thread whose name_blob is
    /// the ENCRYPTED {app, title}, key wrapped only to us.
    public func openOrCreateAppThread(app: String, title: String) async -> String? {
        if let existing = threads.first(where: { $0.appId == app }) { return existing.id }
        guard let api, !myUserId.isEmpty else { return nil }
        let userPub = instance.userPub
        let built: (nameBlob: String, wrapped: String)? =
            await Task.detached(priority: .userInitiated) {
                let raw = ECIES.randomAESKey()
                guard let key = try? GroupKey(rawKey: raw),
                      let nameBlob = try? key.encryptJSON(["app": app, "title": title]),
                      let wrapped = try? ECIES.wrap(rawKey: raw, recipientPubB64: userPub)
                else { return nil }
                return (nameBlob, wrapped)
            }.value
        guard let built,
              case .success(let tid) = await api.createThread(
                  kind: "self", nameBlob: built.nameBlob,
                  members: [["user_id": myUserId, "wrapped": built.wrapped]]) else {
            return nil
        }
        await refresh()
        return tid
    }

    // "A" / "A & B" / "A, B & C" / "A, B & N more" — keep in lockstep with
    // format.js's autoGroupTitle so a chat is called the same thing everywhere.
    /// Which `kind` a new chat is created as. The caller's `group` intent
    /// wins outright — an OPEN group legitimately starts with nobody but its
    /// creator (others find it in Discover), and before this an empty member
    /// list made it a kind:"self" thread, i.e. a second "Notes" (the group's
    /// name and open_key silently dropped). Mirrors the web's
    /// createThread(otherIds, {group}), which never derives "self" here.
    nonisolated public static func threadKind(others: [String], group: Bool) -> String {
        if group { return "group" }
        if others.isEmpty { return "self" }
        return others.count > 1 ? "group" : "dm"
    }

    nonisolated public static func autoGroupTitle(_ names: [String]) -> String {
        switch names.count {
        case 0: return "Group"
        case 1: return names[0]
        case 2: return "\(names[0]) & \(names[1])"
        case 3: return "\(names[0]), \(names[1]) & \(names[2])"
        default: return "\(names[0]), \(names[1]) & \(names.count - 2) more"
        }
    }
}

// 🤖 A screen name accepted while the instance key hadn't reached this device
// yet (#1376): parked per-instance and published by the first refresh that
// holds the key, so "set my name" — from Settings or the welcome flow's name
// step — never silently vanishes for a keyless joiner. Just a name, no key
// material, so UserDefaults is fine (main-actor writes only, like ReadState).
@MainActor
enum PendingLabel {
    static func key(_ instanceID: String) -> String { "lchat.pendingLabel|" + instanceID }
    static func park(_ name: String, instanceID: String) {
        UserDefaults.standard.set(name, forKey: key(instanceID))
    }
    static func peek(instanceID: String) -> String? {
        let name = UserDefaults.standard.string(forKey: key(instanceID))
        return (name?.isEmpty ?? true) ? nil : name
    }
    static func clear(instanceID: String) {
        UserDefaults.standard.removeObject(forKey: key(instanceID))
    }
}

// Per-thread read state (last-seen message time). Just timestamps — no secrets —
// so UserDefaults is fine (the keys + private material stay in the Keychain).
// Public: the iOS screen reads the pre-tap watermark to anchor unreads.
// The local value is a floor: refresh() folds the server's synced watermark
// forward into it, so reads on the user's other devices land here too.
public enum ReadState {
    private static func key(_ instance: String, _ thread: String) -> String {
        "lchat.seen|\(instance)|\(thread)"
    }
    public static func lastSeen(instance: String, thread: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: key(instance, thread)))
    }
    public static func setLastSeen(instance: String, thread: String, at: Int64) {
        UserDefaults.standard.set(Int(at), forKey: key(instance, thread))
    }

    // A deliberate device-local "mark as unread": the lastAt of the message it
    // was applied to (0 = none). Kept beside the watermark, not inside it — the
    // server fold is forward-only and would immediately erase a wound-back
    // timestamp. Retires itself once anything newer arrives (the stored value
    // stops matching the thread's lastAt).
    private static func unreadKey(_ instance: String, _ thread: String) -> String {
        "lchat.unread|\(instance)|\(thread)"
    }
    public static func manualUnreadAt(instance: String, thread: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: unreadKey(instance, thread)))
    }
    public static func setManualUnread(instance: String, thread: String, at: Int64) {
        if at <= 0 {
            UserDefaults.standard.removeObject(forKey: unreadKey(instance, thread))
        } else {
            UserDefaults.standard.set(Int(at), forKey: unreadKey(instance, thread))
        }
    }
}
