import LChatCore
import SwiftUI
import UIKit

@main
struct LChatApp: App {
    @UIApplicationDelegateAdaptor(PushManager.self) private var push
    @StateObject private var app = AppState()

    init() {
        // Reading a chat clears its delivered notifications (PR #260) — wired
        // here because the shared ThreadStore can't depend on the app target.
        ThreadStore.onMarkRead = { PushManager.clearDelivered(thread: $0) }
        // Sockets heartbeat "active" while the app is frontmost (presence +
        // push suppression) — wired per platform because LChatCore can't see UIKit.
        ChatSocket.appIsActive = { UIApplication.shared.applicationState == .active }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}

// Owns the persisted list of instances (workspaces). Each instance carries its own
// keypair; the list lives in the Keychain (InstancesStore).
final class AppState: ObservableObject {
    @Published var instances: [SavedInstance]
    // Per-instance server photos (id -> image) shown in the server switcher. Public
    // branding served in the clear at /api/server-avatar (not an E2E blob), so it's
    // fetched directly here rather than through AvatarLoader.
    @Published var serverAvatars: [String: UIImage] = [:]

    init() { instances = InstancesStore.load() }

    /// Sign-out's second half: AppReset has already wiped the stores — drop
    /// the in-memory mirror so the UI folds back to first-run without
    /// relaunching (nothing here re-persists).
    func eraseAll() {
        instances = []
        serverAvatars = [:]
    }

    /// Fetch each server's photo for the switcher. /api/group is public and reports
    /// whether a photo is set, so this works with no key and only fetches the bytes
    /// when one exists (and only when we don't already have it). Cheap + idempotent —
    /// safe to call whenever the drawer appears or the instance set changes.
    @MainActor
    func loadServerAvatars() async {
        for inst in instances {
            guard let base = inst.baseURL else { continue }
            let api = LChatAPI(baseURL: base, token: inst.deviceToken)
            let info = await api.serverInfo()
            if info.hasAvatar {
                if serverAvatars[inst.id] == nil, let data = await api.serverAvatar(),
                   let image = UIImage(data: data) {
                    serverAvatars[inst.id] = image
                }
            } else if serverAvatars[inst.id] != nil {
                serverAvatars[inst.id] = nil // photo removed on the server — drop back to initials
            }
        }
    }

    /// Add a new instance, or replace one with the same id (re-join). Both are
    /// deliberate acts, so the entry is stamped addedAt=now (unless the caller
    /// set it) — that's what lets it beat an older home-page removal tombstone.
    func add(_ inst: SavedInstance) {
        var inst = inst
        if inst.addedAt == nil { inst.addedAt = Date().timeIntervalSince1970 * 1000 }
        if let i = instances.firstIndex(where: { $0.id == inst.id }) {
            instances[i] = inst
        } else {
            instances.append(inst)
        }
        InstancesStore.save(instances)
        HomeSync.pushSoon(instances: instances)
    }

    func remove(_ inst: SavedInstance) {
        instances.removeAll { $0.id == inst.id }
        InstancesStore.save(instances)
        // Sync never deletes from the vault — the removed space just stops being
        // device-ordered and tails as a vault-only entry (see HomeSync).
        HomeSync.pushSoon(instances: instances)
    }

    /// Reorder the server list (drag in the drawer). The array order IS the
    /// display order, so persisting it is all there is to it.
    func move(from source: IndexSet, to destination: Int) {
        instances.move(fromOffsets: source, toOffset: destination)
        InstancesStore.save(instances)
        HomeSync.pushSoon(instances: instances)
    }

    /// Sign-in merge — the vault wins: apply its stars + names to servers this
    /// device already has, and its array order (device-only servers tail, in
    /// their existing relative order). One save, no push — the caller pushes
    /// once after the whole merge, so the write-back reflects the merged state.
    func applyVault(_ entries: [(url: String, starred: Bool, archived: Bool, name: String?)]) {
        for e in entries {
            guard let i = instances.firstIndex(where: { $0.origin == e.url }) else { continue }
            instances[i].starred = e.starred ? true : nil
            instances[i].archived = e.archived ? true : nil
            if let n = e.name, !n.isEmpty { instances[i].groupName = n }
        }
        var rest = instances
        var out: [SavedInstance] = []
        for url in entries.map(\.url) {
            if let i = rest.firstIndex(where: { $0.origin == url }) { out.append(rest.remove(at: i)) }
        }
        instances = out + rest
        InstancesStore.save(instances)
    }

    /// Reorder within ONE star group (the drawer's starred and "More" sections
    /// each drag independently — mirroring home's independent lists). Offsets
    /// are relative to that group's own array; the other group is untouched.
    func moveInGroup(starred: Bool, from source: IndexSet, to destination: Int) {
        var group = instances.filter { $0.isStarred == starred }
        let other = instances.filter { $0.isStarred != starred }
        group.move(fromOffsets: source, toOffset: destination)
        // Normalised starred-first, matching toggleStar's boundary invariant.
        instances = starred ? group + other : other + group
        InstancesStore.save(instances)
        HomeSync.pushSoon(instances: instances)
    }

    /// Star or unstar a space. Starring sends it to the END of the starred group;
    /// unstarring sends it to the TOP of the rest — matching the home vault's
    /// toggleStar so the array order stays in lockstep (the vault write-back,
    /// when signed in, is layered on top of this).
    func toggleStar(_ inst: SavedInstance) {
        guard let target = instances.first(where: { $0.id == inst.id }) else { return }
        var updated = target
        updated.starred = target.isStarred ? nil : true
        let starred = instances.filter { $0.id != inst.id && $0.isStarred }
        let others = instances.filter { $0.id != inst.id && !$0.isStarred }
        instances = starred + [updated] + others
        InstancesStore.save(instances)
        HomeSync.pushSoon(instances: instances)
    }

    /// Merge a PULLED vault into this device (the foreground sync): removals
    /// made on the home page apply first (tombstones drop our stale copies),
    /// spaces signed into elsewhere are added (their credentials ride the
    /// vault), then the vault's stars/archive/names/order apply — the same
    /// vault-wins rule as sign-in. No push back: the device state now equals
    /// the vault.
    func merge(vault contents: HomeVault.Contents) {
        dropTombstoned(contents.removed)
        for s in contents.servers {
            guard let creds = s.credentials,
                  !instances.contains(where: { $0.origin == s.url }),
                  // An entry AND a tombstone (a stale client re-pushed after the
                  // removal): adding it would stamp addedAt=now, and the next
                  // push would read that as a deliberate re-add and clear the
                  // tombstone vault-wide. Let the vault heal instead.
                  HomeVault.tombstonedAt(contents.removed, url: s.url) == 0 else { continue }
            instances.append(SavedInstance(
                origin: s.url, deviceToken: creds.token,
                screenName: creds.name ?? s.name ?? "",
                userPub: creds.userPub, userPriv: creds.userPriv,
                groupName: s.name ?? "",
                starred: s.isStarred ? true : nil,
                archived: s.isArchived ? true : nil,
                addedAt: Date().timeIntervalSince1970 * 1000))
        }
        applyVault(contents.servers.map {
            (url: $0.url, starred: $0.isStarred, archived: $0.isArchived, name: $0.name)
        })
    }

    /// Apply home-page removals to this device: drop any instance whose vault
    /// tombstone is newer than when the device gained it. In-memory + persist
    /// only — deliberately no push (push independently skips tombstoned
    /// entries, so there's nothing to write back).
    func dropTombstoned(_ removed: [HomeVault.Tombstone]?) {
        guard let removed, !removed.isEmpty else { return }
        let before = instances.count
        instances.removeAll {
            HomeVault.tombstonedAt(removed, url: $0.origin) > ($0.addedAt ?? 0)
        }
        if instances.count != before { InstancesStore.save(instances) }
    }

    /// Archive or unarchive a space: hidden from the drawer's main lists,
    /// grouped under Archived. Repositions with the home vault's setArchived
    /// semantics so the array order stays in lockstep: archiving drops the star
    /// and lands at the TOP of the archived group; unarchiving lands at the
    /// BOTTOM of the active list. Both are the active/archived boundary — one
    /// insert.
    func toggleArchive(_ inst: SavedInstance) {
        guard let target = instances.first(where: { $0.id == inst.id }) else { return }
        var updated = target
        let on = !target.isArchived
        updated.archived = on ? true : nil
        if on { updated.starred = nil }   // leaving the rail
        let starred = instances.filter { $0.id != inst.id && $0.isStarred && !$0.isArchived }
        let others = instances.filter { $0.id != inst.id && !$0.isStarred && !$0.isArchived }
        let archived = instances.filter { $0.id != inst.id && $0.isArchived }
        instances = starred + others + [updated] + archived
        InstancesStore.save(instances)
        HomeSync.pushSoon(instances: instances)
    }

    /// Persist resolved fields discovered after first load (our user id, group name).
    func note(id: String, myUserId: String? = nil, groupName: String? = nil) {
        guard let i = instances.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if let uid = myUserId, !uid.isEmpty, instances[i].myUserId != uid {
            instances[i].myUserId = uid; changed = true
        }
        if let name = groupName, !name.isEmpty, instances[i].groupName != name {
            instances[i].groupName = name; changed = true
        }
        if changed {
            InstancesStore.save(instances)
            HomeSync.pushSoon(instances: instances)  // names feed the vault entries
        }
    }
}

// Holds the live navigation: which instance (server) is open and its ThreadStore.
// One ThreadStore at a time, swapped when the server changes, so the chat list and
// the feed observe the same store.
@MainActor
final class NavModel: ObservableObject {
    @Published var instanceID: String?
    @Published var store: ThreadStore?

    func selectInstance(_ inst: SavedInstance?) {
        guard inst?.id != instanceID else { return }
        instanceID = inst?.id
        store = inst.map { ThreadStore(instance: $0) }
        // Remembered across launches: reopening the app (or restoring a
        // backup) lands in the space you were last in.
        if let id = inst?.id {
            UserDefaults.standard.set(id, forKey: "lastInstanceID")
        }
    }
}

// The shell, structured like the Mac app translated to a phone: the main index is
// the active server's chat list; the top-left server button slides in an overlay
// (the Mac rail as a drawer) to switch servers or add one; tapping a chat pushes
// its feed.
struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject private var push: PushManager
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var nav = NavModel()
    // Drives the first-run "Sign in with Eleven" ceremony + restore state.
    @StateObject private var signIn = HomeSignInModel()
    @State private var path: [String] = [] // pushed thread ids
    // Logical open state: drives hit-testing, accessibility, and external opens
    // (the server button, a chat select, an invite link). Kept in step with
    // `drawerPos` by onChange below.
    @State private var showServers = false
    // Where the drawer actually sits: 0 closed … 1 open. The single source of
    // truth for the panel's position, so it can't glitch on a fast flick: a drag
    // writes it live, and release animates it straight to a rest state. (The old
    // design summed a `showServers ? 1 : 0` base with the live drag; at release
    // those two updates landed on different ticks, so the drawer darted to one
    // and snapped back to the other — the flick "bounce".)
    @State private var drawerPos: CGFloat = 0
    // The drawer position captured when the current drag began, or nil when no
    // drag is in flight — the baseline the live translation is added onto.
    @State private var dragBaseline: CGFloat?
    // True only while a finger is down. @GestureState so a system-cancelled drag
    // (the list's scroll recognizer wins) auto-clears it; we watch it to snap a
    // stranded drawer back to rest instead of wedging the screen half-open.
    @GestureState private var dragging = false
    // True from the instant a finger lands in the drawer's opening zone (the left
    // edge) until it lifts. We freeze the list's scroll on this, not on the drag
    // engaging: the list's pan starts in the first few points of movement, and
    // once it's scrolling `.scrollDisabled` can't call it back — so the lock has
    // to be in place *before* the finger moves. Set from touch-down by a UIKit
    // probe (EdgeTouchReporter) that observes the touch without consuming it; a
    // SwiftUI zero-distance drag would do the same but swallow the list's taps.
    @State private var edgeTouch = false
    // Create-a-space (the goes-to-eleven flow): whether home offers it (GET
    // /api/features), and the in-flight model while the instrument is up
    // (item-based presentation — no present-before-content race).
    @State private var spacesOffered = false
    @State private var createModel: CreateSpaceModel?
    // The space-switch transition: the outgoing list fades into the brand's
    // smoke-and-motes scene while the next space loads (SpaceSwitchScene.swift).
    @StateObject private var switchScene = SpaceSwitchModel()

    private let drawerWidth: CGFloat = 300
    // Slide-in / settle curve. easeOut decelerates into place and never
    // overshoots, so there's no bounce by construction.
    private let drawerSettle: Animation = .easeOut(duration: 0.22)

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let store = nav.store {
                    // Freeze the list's own scroll while a finger that could be
                    // opening the drawer is down at the edge, so a diagonal pull
                    // slides the drawer without the list behind scrolling under it
                    // (the drag is simultaneous, so the list keeps its recognizer).
                    ThreadListView(store: store, path: $path, showServers: $showServers,
                                   lockScroll: edgeTouch)
                } else {
                    noServers
                }
            }
            // The switch scene covers only the LIST — inside the stack, under
            // the navigation chrome, so the header, search and toolbar hold
            // still while the chats crossfade through smoke.
            .overlay { SpaceSwitchOverlay(model: switchScene) }
        }
        .overlay { drawer }
        // Load server photos once at launch (and when the server set changes) so both
        // the toolbar server button and the drawer show them without opening anything.
        .task(id: Set(app.instances.map(\.id))) { await app.loadServerAvatars() }
        .simultaneousGesture(drawerDragGesture)
        // Flips edgeTouch the moment a finger lands in the drawer's opening zone,
        // so the list is already scroll-locked before it can move. A UIKit probe
        // (not a SwiftUI gesture) so it observes the touch-down without stealing
        // the list's row taps.
        .background(EdgeTouchReporter(edgeWidth: 44) { edgeTouch = $0 })
        // Any open/close that isn't a drag — the server button, a chat select, an
        // invite link — just flips showServers; the drawer follows it here, so the
        // slide is defined in exactly one place (the implicit .animation below).
        .onChange(of: showServers) { _, open in drawerPos = open ? 1 : 0 }
        // A drag the system cancelled fires no onEnded (a recognizer stole it),
        // so dragBaseline is still set: snap the stranded panel to its nearest
        // rest state rather than leaving it parked mid-screen.
        .onChange(of: dragging) { _, active in
            guard !active, dragBaseline != nil else { return }
            dragBaseline = nil
            let open = drawerPos > 0.5
            showServers = open
            drawerPos = open ? 1 : 0
        }
        .onAppear {
            if nav.instanceID == nil { nav.selectInstance(rememberedInstance) }
            // Someone with chats wants to hear about them (no-op without the
            // push entitlement; asks permission the first time).
            if !app.instances.isEmpty { push.enablePush() }
            // A cold-launch notification tap is already waiting here (delivered
            // before this view could subscribe) — route it now.
            routeNotificationTap()
            pullHome()
            routeChangelogTap()
        }
        // Sign-in restore populates instances while the first-run screen is
        // up — carry the user straight into their spaces rather than leaving
        // them parked on the welcome screen.
        .onChange(of: app.instances.map(\.id)) { _, _ in
            guard nav.instanceID == nil, let inst = rememberedInstance else { return }
            nav.selectInstance(inst)
            push.enablePush()
        }
        // A tap that arrives while we're already up: the published id changes and
        // this fires. (onAppear covers the cold-launch case where it was set first.)
        .onChange(of: push.pendingThreadID) { _, _ in routeNotificationTap() }
        .onChange(of: push.pendingChangelogTap) { _, _ in routeChangelogTap() }
        // Coming back to the app re-fetches the active server's chats, so a chat
        // started with us while we were away (thread creation sends no push) is
        // there when we look. The `.task(id:)` in ThreadListView only fires on first
        // appear / server switch, so foregrounding otherwise never refreshed.
        .onChange(of: scenePhase) { _, phase in
            refreshInbox(when: phase == .active)
            // Foregrounding also pulls the vault: a star/archive made on the
            // home page (or another device) lands here without a re-sign-in.
            if phase == .active { pullHome() }
            // Leaving for the background arms the next Background App Refresh
            // wake, so chats keep syncing into the local store while we sleep.
            if phase == .background, !app.instances.isEmpty { BackgroundRefresh.schedule() }
        }
        // A push landing while we're open (see PushManager.inboxPing) refreshes live.
        .onChange(of: push.inboxPing) { _, _ in refreshInbox(when: true) }
        // Whether the drawer offers "Create a new space" — home must offer it
        // and the member must already have a space (the web's canCreateSpace
        // gate; the server enforces the same with 403 not_eligible).
        .task(id: "\(app.instances.isEmpty)-\(signIn.sessionExists)") {
            guard signIn.sessionExists, !app.instances.isEmpty else { return }
            spacesOffered = await HomeClient().features()
        }
        .fullScreenCover(item: $createModel) { model in
            CreateSpaceSheet(model: model)
        }
        // A features() fetch that failed once must not hide the affordance for
        // the whole session — re-check whenever the drawer opens.
        .onChange(of: showServers) { _, open in
            guard open, !spacesOffered, signIn.sessionExists, !app.instances.isEmpty else { return }
            Task { spacesOffered = await HomeClient().features() }
        }
    }

    // The goes-to-eleven create flow. The WHOLE pipeline (provision → claim →
    // setup_complete) runs inside `create`, under "Building your space" — the
    // instance is persisted (and vault-pushed) before success is ever shown,
    // so quitting at the confetti can't strand a half-born space.
    private func makeCreateModel() -> CreateSpaceModel {
        CreateSpaceModel(
            create: { [weak app] in
                // Carry the name you already go by (your most recent space).
                let screenName = await MainActor.run {
                    app?.instances.first(where: { !$0.isArchived })?.screenName
                        ?? app?.instances.first?.screenName ?? ""
                }
                let inst = try await SpaceCreationFlow.run(screenName: screenName)
                await MainActor.run { app?.add(inst) }
                return inst
            },
            finish: { inst, _ in
                select(inst)
                createModel = nil
            },
            cancel: { createModel = nil })
    }

    // The space to open when none is selected: the one last open on this
    // device, else the first in the list (vault order — starred first).
    private var rememberedInstance: SavedInstance? {
        let last = UserDefaults.standard.string(forKey: "lastInstanceID")
        return app.instances.first { $0.id == last } ?? app.instances.first
    }

    // The silent vault pull (no-op when signed out or rate-limited).
    private func pullHome() {
        Task {
            if let contents = await HomeSync.pull() { app.merge(vault: contents) }
        }
    }

    // Re-fetch the active server's thread list, unless one is already in flight (the
    // cold-launch `.task` load, a pull-to-refresh, or an overlapping trigger).
    private func refreshInbox(when: Bool) {
        guard when, let store = nav.store, !store.loading else { return }
        Task { await store.refresh() }
    }

    // A tapped notification lands in its chat: the shared key store knows which
    // instance the thread belongs to, so we switch servers if needed and push the
    // chat. Idempotent — clears the pending id so re-firing (incl. our own nil-out)
    // is a no-op.
    private func routeNotificationTap() {
        guard let threadID = push.pendingThreadID else { return }
        push.pendingThreadID = nil
        guard let entry = SharedThreadKeys.lookup(threadID: threadID),
              let inst = app.instances.first(where: { $0.origin == entry.origin }) else { return }
        if nav.instanceID != inst.id {
            path = []
            nav.selectInstance(inst)
        }
        if path.last != threadID { path.append(threadID) }
    }

    // A tapped "What's new" banner (the release-notes push, announce.go). The
    // payload carries no thread id — the Admin thread's name rides encrypted, so
    // the server can't address it — so resolve locally: open the CURRENT space's
    // Admin app-thread if it has one, else just land in the app. The banner
    // title names the space, so a multi-space admin can see which one updated.
    private func routeChangelogTap() {
        guard push.pendingChangelogTap else { return }
        push.pendingChangelogTap = false
        guard let admin = nav.store?.threads.first(where: { $0.appId == "admin" }) else { return }
        if path.last != admin.id { path.append(admin.id) }
    }

    private func select(_ inst: SavedInstance) {
        showServers = false
        // Re-picking the space you're already in loads nothing — no transition.
        guard inst.id != nav.instanceID else { return }
        // First join included: ask for notification permission the moment there's
        // a chat worth hearing about, and (re)register this instance.
        push.enablePush()
        push.subscribeNewInstance(inst)
        // The current chat list fades into the smoke-and-motes scene; the real
        // swap happens at full cover, and the reveal waits for the new space's
        // chats plus a minimum beat (SpaceSwitchModel has the choreography).
        switchScene.begin {
            path = [] // pushed chats belong to the previous server
            nav.selectInstance(inst)
            return nav.store
        }
    }

    // The drawer is always present, positioned by drawerPos — that's what
    // lets a drag slide it in under the finger rather than just toggling it.
    @ViewBuilder private var drawer: some View {
        let progress = drawerPos
        ZStack(alignment: .leading) {
            Color.black.opacity(0.35 * progress)
                .ignoresSafeArea()
                .onTapGesture { showServers = false }
                // The scrim carries its own copy of the drag: gestures attached
                // right where the touch lands are the only ones that reliably
                // beat the UIKit recognizers layered through this hierarchy.
                .gesture(drawerDragGesture)
                // Hit-testing must NOT depend on the live drag: flipping it
                // mid-gesture pulls the surface out from under the finger and
                // cancels the very drag that's closing the drawer.
                .allowsHitTesting(showServers)
            ServerDrawer(
                activeID: nav.instanceID,
                signIn: signIn,
                onSelect: select,
                onSignOut: {
                    // Sign out = clear this device (the spaces live in the
                    // member's Eleven account; signing back in restores them).
                    // A last sync push first, so even seconds-old changes are
                    // in the account before the wipe; then wipe, drop the
                    // in-memory mirrors, and fold to first-run in place.
                    Task {
                        if let session = HomeSessionStore.load() {
                            _ = await HomeSync.push(instances: app.instances, session: session)
                        }
                        AppReset.wipeAll()
                        app.eraseAll()
                        signIn.refreshSession()
                        path = []
                        nav.selectInstance(nil)
                        showServers = false
                    }
                },
                spacesOffered: spacesOffered,
                onCreate: {
                    createModel = makeCreateModel()
                    showServers = false
                }
            )
            .offset(x: (progress - 1) * drawerWidth)
            .allowsHitTesting(showServers)
            // Fully closed = gone: VoiceOver shouldn't focus an offscreen drawer.
            .accessibilityHidden(progress == 0)
        }
        // Snaps animate; while the finger is down (dragBaseline set) the drawer
        // tracks it raw. Because progress is now a single value that the drag
        // leaves exactly where the finger let go, this tween always runs from the
        // release point straight to the rest state — nothing to bounce off.
        .animation(dragBaseline == nil ? drawerSettle : nil, value: progress)
        // The overlay owns hit-testing while open, so it must carry the drag
        // gesture too — the root's copy only ever sees the edge-open.
        .simultaneousGesture(drawerDragGesture)
    }

    // Drag from the left edge to pull the drawer in (or drag it back closed from
    // anywhere while open). Root screen only — in a pushed chat the left edge
    // belongs to back-swipe, and the feed owns its own horizontal gestures.
    private var drawerDragGesture: some Gesture {
        DragGesture(minimumDistance: 15)
            // Just a liveness flag; @GestureState auto-clears it on cancel so the
            // onChange(dragging) recovery above can rescue a stranded drag.
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { v in
                if dragBaseline == nil {
                    // Engage only for a horizontal pull — from the edge to open,
                    // from anywhere to close — so list scrolling stays untouched.
                    guard engages(v) else { return }
                    dragBaseline = drawerPos
                }
                guard let base = dragBaseline else { return }
                drawerPos = min(1, max(0, base + v.translation.width / drawerWidth))
            }
            .onEnded { v in
                guard let base = dragBaseline else { return }
                dragBaseline = nil
                // Settle by where the flick was *headed*, not where the finger
                // happened to lift — a quick flick commits even if it barely moved.
                let predicted = min(1, max(0, base + v.predictedEndTranslation.width / drawerWidth))
                let open = predicted > 0.5
                showServers = open
                drawerPos = open ? 1 : 0
            }
    }

    private func engages(_ v: DragGesture.Value) -> Bool {
        guard path.isEmpty else { return false }
        guard abs(v.translation.width) > abs(v.translation.height) else { return false }
        return showServers || v.startLocation.x < 44
    }

    // First run: "Sign in with Eleven" is the ONLY door (Paul's call — no
    // paste-a-link; joining lives on the web, a native join flow comes later).
    // The ceremony is iOS 18-only (PRF), so iOS 17 says so instead.
    @ViewBuilder private var noServers: some View {
        if #available(iOS 18.0, *) {
            SignInFirstRun(model: signIn)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 44)).foregroundStyle(.secondary)
                Text("Sign in needs iOS 18").font(.headline)
                Text("Update your iPhone to sign in to Eleven — or use your space in the browser meanwhile.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
        }
    }
}
