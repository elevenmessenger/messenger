import LChatCore
import SwiftUI

// The main index: the active server's chats (DMs, groups, Notes), each with a
// decrypted name + last-message preview. Tapping one pushes its feed; the top-left
// space button (avatar + name) drops down the space switcher. The ThreadStore does
// the native ECIES unwrap + preview decryption; this view is just presentation.
struct ThreadListView: View {
    @State private var showSettings = false
    @EnvironmentObject var app: AppState
    @ObservedObject var store: ThreadStore
    @Binding var path: [String]
    @Binding var showSwitcher: Bool
    // The switcher's collaborators, owned by RootView (which owns the nav,
    // the sign-in model and the create-a-space flow).
    let signIn: HomeSignInModel
    var spacesOffered = false
    var onSelect: (SavedInstance) -> Void = { _ in }
    var onSignOut: () -> Void = {}
    var onCreate: () -> Void = {}
    @State private var showNew = false
    @State private var search = ""
    @Environment(\.scenePhase) private var scenePhase
    // Files waiting in the share-extension inbox (app-group container).
    @State private var shareFiles: [URL] = []

    // One landing check per view lifetime (WelcomeLanding's UserDefaults flag
    // makes it once per device+instance across launches).
    @State private var welcomeChecked = false

    // The switcher's follow-up surfaces: the More sheet and the sign-out
    // confirmation present here (not inside the popover), so they outlive its
    // dismissal; `followUp` carries the tapped action across that dismissal.
    private enum SwitcherFollowUp { case more, create, signOut }
    @State private var followUp: SwitcherFollowUp?
    @State private var showAllSpaces = false
    @State private var confirmSignOut = false

    // The funnel menu's filters (web parity: Online only + People/Bots/Apps).
    @State private var filterOnline = false
    @State private var filterPeople = true
    @State private var filterBots = true
    @State private var filterApps = true
    private var filtering: Bool { filterOnline || !filterPeople || !filterBots || !filterApps }

    // Mirrors renderThreadList in web/static/chat.js: a search reveals everything
    // that matches (so a closed chat can be found and reopened), while the default
    // list hides closed (hidden) chats. Case-insensitive match on the chat name.
    // The funnel filters then narrow whatever the search/default produced.
    private var visibleThreads: [ChatThread] {
        let q = search.trimmingCharacters(in: .whitespaces)
        var base = q.isEmpty
            ? store.threads.filter { !$0.hidden }
            : store.threads.filter { $0.title.localizedCaseInsensitiveContains(q) }
        if filtering {
            base = base.filter {
                store.passesFilter($0, onlineOnly: filterOnline,
                                   people: filterPeople, bots: filterBots, apps: filterApps)
            }
        }
        return base
    }

    // The active server's name (falls back to the host until the group name loads).
    private var serverTitle: String {
        store.instanceName.isEmpty ? store.instance.displayName : store.instanceName
    }

    var body: some View {
        // A UIKit UICollectionView list, not SwiftUI's List — see ThreadListCollection
        // for why (stock UITableView row highlight that SwiftUI's List can't match).
        Group {
            if search.trimmingCharacters(in: .whitespaces).isEmpty {
                ThreadListCollection(
                    threads: visibleThreads,
                    onSelect: { path.append($0) },
                    onClose: { store.setHidden($0, true) },
                    onPin: { store.setPinned($0, !$0.pinned) },
                    onToggleUnread: { $0.unread ? store.markRead($0) : store.markUnread($0) },
                    onRefresh: { await load() }
                )
                // Extend under the nav bar (and home indicator) so the list scrolls
                // *behind* the frosted bar; the collection view's automatic content
                // inset still rests the first row below the bar.
                .ignoresSafeArea(edges: [.top, .bottom])
            } else {
                // Searching swaps in the results view (the Mac typeahead's iOS
                // shape): conversations by title, then full-text message hits
                // from the local store.
                searchResults
            }
        }
        // An active funnel says so in words, in the layout, right where the
        // missing rows would be — the toolbar's filled glyph alone proved too
        // quiet a cue when a chat silently vanished from the list. Occupies
        // safe-area space (never floats over rows), with a one-tap way back.
        .safeAreaInset(edge: .top, spacing: 0) {
            if filtering { filterChip }
        }
        .searchable(text: $search, prompt: "Search chats")
        // A fresh member lands straight in Eleven's welcome conversation (the
        // web's maybeStartWelcome, natively): open the welcome app-thread on
        // first entry while its conversation is unfinished — the thread's
        // webview runs the same client-local script the web runs.
        .onReceive(store.$threads) { list in
            guard !welcomeChecked, !list.isEmpty else { return }
            welcomeChecked = true
            Task {
                // Creators land in the admin SETUP conversation, joiners in
                // the WELCOME one — mutually exclusive by construction (a
                // creator has no welcome thread, a joiner no pending setup).
                if let setup = await SetupLanding.threadToLand(instance: store.instance, threads: list),
                   path.isEmpty {
                    path.append(setup.id)
                } else if let welcome = await WelcomeLanding.threadToLand(instance: store.instance, threads: list),
                          path.isEmpty {
                    path.append(welcome.id)
                }
            }
        }
        .overlay { if store.loading && store.threads.isEmpty { ProgressView() } }
        .overlay { if !store.loading && store.threads.isEmpty { empty } }
        // The funnel can narrow the list to nothing — say so instead of
        // presenting a silently blank pane.
        .overlay {
            if !store.loading, !store.threads.isEmpty, filtering, visibleThreads.isEmpty,
               search.trimmingCharacters(in: .whitespaces).isEmpty {
                filteredEmpty
            }
        }
        .navigationTitle("Chats") // also backs the chat screen's back button
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The screen's identity: the space's avatar + name, one control —
            // tapping it drops down the space switcher, anchored underneath.
            ToolbarItem(placement: .topBarLeading) {
                Button { showSwitcher = true } label: {
                    HStack(spacing: 7) {
                        Avatar(name: serverTitle, size: 26,
                               photo: app.serverAvatars[store.instance.id])
                        Text(serverTitle)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 200)
                }
                .accessibilityLabel("Servers")
                // On iPhone .popover presents as a sheet unless told otherwise
                // (iOS 16.4+); adapted, it's the menu-like anchored card we
                // want — rounded, shadowed, dismissed by tapping outside.
                .popover(isPresented: $showSwitcher, arrowEdge: .top) {
                    SpaceSwitcherPanel(
                        activeID: store.instance.id,
                        signIn: signIn,
                        spacesOffered: spacesOffered,
                        onSelect: onSelect,
                        onMore: { queueFollowUp(.more) },
                        onCreate: { queueFollowUp(.create) },
                        onSignOut: { queueFollowUp(.signOut) })
                        .presentationCompactAdaptation(.popover)
                        // Runs the follow-up a switcher row queued, once the
                        // popover content is actually off screen (presenting
                        // in the same tick as a dismissal reliably drops it).
                        .onDisappear(perform: runFollowUp)
                }
            }
            // The space name in the leading button is the title now — blank
            // the principal slot so the inline navigationTitle ("Chats", which
            // pushed screens' back buttons still need) doesn't render a
            // second, centered title.
            ToolbarItem(placement: .principal) {
                Text(verbatim: "")
            }
            // Cog then filter, each its OWN glass capsule (the spacer splits
            // them) — settings and filtering are unrelated acts, not a group.
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Server settings")
            }
            if #available(iOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            // List filters (web's funnel beside search): online-only + the
            // People/Bots/Apps categories. Filled glyph while narrowing.
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // A picker in a fixed order — the checkmark marks the view
                    // you're in, and the usual accidental tap (the top row,
                    // while unfiltered) re-picks "All chats", a no-op.
                    Picker("View", selection: $filterOnline) {
                        Text("All chats").tag(false)
                        Text("Online only").tag(true)
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Toggle("People", isOn: $filterPeople)
                    Toggle("Bots", isOn: $filterBots)
                    Toggle("Apps", isOn: $filterApps)
                } label: {
                    Image(systemName: filtering
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Filter chats")
            }
            // Compose sits beside the bottom search field, like Messages.
            // Pre-26 systems keep it top-right (no bottom search bar there).
            if #available(iOS 26.0, *) {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.fixed, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New chat")
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New chat")
                }
            }
        }
        .sheet(isPresented: $showNew) {
            NewChatView(store: store) { newID in path.append(newID) }
        }
        .sheet(isPresented: $showSettings) {
            ServerSettingsSheet(store: store)
        }
        // The switcher's More: the full space list (management lives there).
        .sheet(isPresented: $showAllSpaces) {
            SpaceListSheet(activeID: store.instance.id) { inst in
                showAllSpaces = false
                onSelect(inst)
            }
        }
        // Sign out clears the device — the switcher row only *requests* it;
        // the destructive confirmation gates the actual wipe.
        .confirmationDialog(
            "Sign out? Your spaces, messages and keys are removed from this iPhone. Sign back in to get them back.",
            isPresented: $confirmSignOut, titleVisibility: .visible
        ) {
            Button("Sign Out & Clear This iPhone", role: .destructive, action: onSignOut)
        }
        // Shared from the system share sheet: pick which chat gets the files.
        .sheet(isPresented: Binding(get: { !shareFiles.isEmpty },
                                    set: { if !$0 { shareFiles = [] } })) {
            NavigationStack {
                List(store.threads.filter { !$0.hidden && !$0.isApp }) { t in
                    Button {
                        NativeChatScreen.pendingShare = (t.id, shareFiles)
                        shareFiles = []
                        path.append(t.id)
                    } label: {
                        HStack(spacing: 10) {
                            Avatar(name: t.title, size: 34, source: t.avatar, photo: t.isEleven ? ElevenBrand.icon : nil, glyph: t.glyph)
                            Text(t.title).font(.body.weight(.medium)).lineLimit(1)
                            if let badge = t.badge { AgentBadge(badge) }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .navigationTitle("Send \(shareFiles.count == 1 ? "photo" : "\(shareFiles.count) items") to…")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            ShareInbox.clear(shareFiles)
                            shareFiles = []
                        }
                    }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { shareFiles = ShareInbox.pending() }
        }
        .onAppear { shareFiles = ShareInbox.pending() }
        .navigationDestination(for: String.self) { id in
            ThreadDestination(store: store, id: id, path: $path)
        }
        // Pull-to-refresh lives on the UIKit collection view (ThreadListCollection),
        // not SwiftUI's .refreshable, since the scroll view is now UIKit's.
        // Keyed on the instance: when the store swaps in place (switching server),
        // SwiftUI reuses this view, so an un-keyed .task would not re-fire and the new
        // server's chats would never load.
        .task(id: store.instance.id) { await load() }
    }

    // ---- search results (conversations + message full-text) -----------------

    @State private var searchHits: [(thread: String, message: MessageStore.StoredMessage)] = []

    private var messageMatches: [(thread: ChatThread, message: MessageStore.StoredMessage)] {
        searchHits.compactMap { hit in
            store.threads.first { $0.id == hit.thread }.map { ($0, hit.message) }
        }
    }

    private var searchResults: some View {
        List {
            if !visibleThreads.isEmpty {
                Section("Conversations") {
                    ForEach(visibleThreads) { t in
                        Button {
                            path.append(t.id)
                        } label: {
                            HStack(spacing: 10) {
                                Avatar(name: t.title, size: 34, source: t.avatar, photo: t.isEleven ? ElevenBrand.icon : nil, glyph: t.glyph)
                                Text(t.title).font(.body.weight(.medium)).lineLimit(1)
                                if let badge = t.badge { AgentBadge(badge) }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            if !messageMatches.isEmpty {
                Section("Messages") {
                    ForEach(Array(messageMatches.enumerated()), id: \.offset) { _, hit in
                        Button {
                            NativeChatScreen.pendingJump = (hit.thread.id, hit.message.id)
                            path.append(hit.thread.id)
                        } label: {
                            HStack(spacing: 10) {
                                Avatar(name: hit.thread.title, size: 34,
                                       source: hit.thread.avatar, glyph: hit.thread.glyph)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(hit.thread.title)
                                        .font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text((hit.message.payload.name.map { "\($0): " } ?? "")
                                         + (hit.message.payload.text ?? ""))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            if visibleThreads.isEmpty && messageMatches.isEmpty {
                ContentUnavailableView.search(text: search)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        // Debounced FTS against the local store — decrypted once at ingest,
        // exactly what the SQLite proposal bought us.
        .task(id: search) {
            let q = search.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { searchHits = []; return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let escaped = "\"" + q.replacingOccurrences(of: "\"", with: "") + "\"*"
            searchHits = Array(await MessageStore.shared
                .search(instance: store.instance.id, query: escaped, limit: 12))
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray").font(.system(size: 36)).foregroundStyle(.secondary)
            Text("No chats yet").font(.headline)
            Text("Tap the compose button to start one.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showNew = true } label: { Text("New chat").frame(maxWidth: 200) }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    // The quiet capsule under the nav bar while the funnel narrows: what the
    // filter is doing in plain words (chatFilterSummary, shared with the Mac)
    // plus the ✕ that restores the defaults. Secondary tones on purpose — it
    // informs, the list stays the subject.
    private var filterChip: some View {
        HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.caption2.weight(.semibold))
            Text(chatFilterSummary(onlineOnly: filterOnline, people: filterPeople,
                                   bots: filterBots, apps: filterApps) ?? "")
                .font(.footnote)
                .lineLimit(1)
            Button { resetFilters() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    // Grow the tap target without growing the capsule.
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .padding(-6)
            .accessibilityLabel("Show all chats")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(.fill.tertiary))
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        // The list scrolls behind this strip (it ignores the top safe area),
        // so frost it like the bar above rather than letting rows collide.
        .background(.bar)
    }

    // Back to the funnel's defaults: every category on, online-only off.
    private func resetFilters() {
        filterOnline = false
        filterPeople = true
        filterBots = true
        filterApps = true
    }

    // The funnel emptied the list. Name the online case — it's the one people
    // actually hit — and fall back to a generic line for the category toggles.
    private var filteredEmpty: some View {
        VStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 36)).foregroundStyle(.secondary)
            Text(filterOnline ? "Nobody is online" : "No chats match your filters")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding()
    }

    // A follow-up action should feel like a menu item: the popover vanishes
    // instantly (a system menu doesn't make you sit through its dismiss
    // animation before the thing you asked for appears) and the next surface
    // is the only transition you see. Animations are force-disabled for the
    // dismissal tick because the popover animates in UIKit, out of reach of
    // the SwiftUI transaction alone.
    private func queueFollowUp(_ next: SwitcherFollowUp) {
        followUp = next
        var t = Transaction()
        t.disablesAnimations = true
        UIView.setAnimationsEnabled(false)
        withTransaction(t) { showSwitcher = false }
        // Re-enabled in runFollowUp, once the popover is actually gone; the
        // timed fallback only covers a dismissal that never reaches onDisappear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { UIView.setAnimationsEnabled(true) }
    }

    // The switcher row that was tapped, executed from the popover content's
    // onDisappear: More / create / sign-out each present a new surface, which
    // drops if presented in the same tick the popover is dismissing.
    private func runFollowUp() {
        UIView.setAnimationsEnabled(true)
        guard let next = followUp else { return }
        followUp = nil
        DispatchQueue.main.async {
            switch next {
            case .more: showAllSpaces = true
            case .create: onCreate()
            case .signOut: confirmSignOut = true
            }
        }
    }

    // One instance-wide socket keeps the LIST live (the Mac sidebar's trick):
    // the hub fans every thread's frames to any member connection, so stored-
    // message activity — including a brand-new member's first message —
    // debounce-refreshes the list without waiting for a pull.
    @State private var liveSocket: ChatSocket?
    @State private var refreshPending = false

    private func startLive() {
        guard liveSocket == nil, let base = store.instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: store.instance.deviceToken)
        socket?.onFrame = { frame in
            // Presence needs no refetch — fold the transition straight into the
            // store (rows re-render off the published change).
            if frame.type == "presence", let uid = frame.user_id, let state = frame.presence {
                store.applyPresence(userID: uid, state: state)
                return
            }
            guard frame.ephemeral != true,
                  ["msg", "edit", "delete"].contains(frame.type) else { return }
            guard !refreshPending else { return }
            refreshPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                refreshPending = false
                Task {
                    #if DEBUG
                    let t0 = CFAbsoluteTimeGetCurrent()
                    await store.refresh()
                    HitchLogger.shared.note("live store.refresh \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))ms")
                    #else
                    await store.refresh()
                    #endif
                }
            }
        }
        socket?.start()
        liveSocket = socket
    }

    private func load() async {
        await store.refresh()
        startLive()
        app.note(id: store.instance.id, myUserId: store.myUserId, groupName: store.instanceName)
        // Warm the top chats off-screen so tapping one attaches an already-built
        // feed — the native mirror of the web's prebuild. Which cache depends on
        // which surface will render: parked ChatFeedModels for the native feed
        // (folded messages + live socket), webviews otherwise.
        NativeFeedModelCache.shared.warm(instance: store.instance,
                                         threads: store.threads.filter { !$0.hidden },
                                         myUserId: store.myUserId)
    }
}

// Resolves a pushed thread id against the (observed) store, tolerating the store
// still loading — a notification tap routes here before the fresh ThreadStore has
// fetched anything, and bailing to "not found" on that race strands the tap.
struct ThreadDestination: View {
    @ObservedObject var store: ThreadStore
    let id: String
    // The navigation path, for surfaces that hop threads (the Eleven
    // conversation's "Say hi to {inviter}" chip).
    @Binding var path: [String]

    var body: some View {
        if let t = store.threads.first(where: { $0.id == id }) {
            chatSurface(t)
                .id(store.instance.id + "|" + t.id) // stable identity per thread (webview reused via FeedWebCache)
                .onAppear {
                    store.markRead(t)
                    store.reopenIfHidden(t) // opening a closed chat reopens it (mirrors web openThread)
                    PushManager.activeThreadID = t.id // suppress banners for the open chat
                }
                .onDisappear {
                    if PushManager.activeThreadID == t.id { PushManager.activeThreadID = nil }
                }
        } else if store.loading || store.threads.isEmpty {
            ProgressView()
                .task { await store.refresh() } // cold-launch tap: make sure a load is in flight
        } else {
            ContentUnavailableView("Chat not found", systemImage: "bubble.left")
        }
    }

    @ViewBuilder private func chatSurface(_ t: ChatThread) -> some View {
        // Mini-app threads take the webview surface — with two native
        // exceptions: Eleven's onboarding conversations (setup, welcome) run
        // on the bundled flow interpreter, and schema-described mini-apps
        // (To-do, Reminders) render the schema-driven Interface plus the
        // companion Chat view. Everything else keeps the webview, whatever
        // the native-feed flag says.
        if !t.isApp {
            NativeChatScreen(instance: store.instance, thread: t, store: store)
        } else if t.appId == "setup" || t.appId == "welcome" {
            ElevenChatScreen(instance: store.instance, thread: t, store: store, path: $path)
        } else if AppSchemaRegistry.hasSchema(for: t.appId), !t.threadKeyB64.isEmpty,
                  let screen = SchemaAppScreen(instance: store.instance, thread: t, store: store) {
            screen
        } else {
            ChatView(instance: store.instance, thread: t, store: store,
                     myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
        }
    }
}
