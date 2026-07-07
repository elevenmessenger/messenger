import LChatCore
import SwiftUI

// THE takeover surface (docs/native-chat.md): a native thread list beside the
// native feed — the Mac's main chat view once an instance has its native
// identity. The webview stays one toggle away (View ▸ Use Web App) for what
// still lives there: mini-apps, admin, profile editing, joining.
struct NativeChatView: View {
    let instance: SavedInstance
    /// Whether this instance's pane is the one on screen (RootView keeps the
    /// others mounted at opacity 0) — gates the feed's window-global swipe
    /// monitor.
    var isActive = true
    @StateObject private var store: ThreadStore
    @State private var selectedID: String?
    // One instance-wide socket keeps the SIDEBAR live: the hub fans every
    // thread's frames to us anyway, so any stored-message activity just
    // schedules a (debounced) roster/thread refresh for previews + unread.
    @State private var liveSocket: ChatSocket?
    @State private var refreshPending = false

    init(instance: SavedInstance, isActive: Bool = true) {
        self.instance = instance
        self.isActive = isActive
        _store = StateObject(wrappedValue: ThreadStore(instance: instance))
    }

    @State private var search = ""
    @State private var showNewChat = false
    @AppStorage("useWebApp") private var useWebApp = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                listHeader
                Divider()
                threadList
            }
            .frame(width: 264)
            Divider()
            feed
        }
        .background(.background)
        .task {
            await store.refresh()
            if selectedID == nil {
                selectedID = store.threads.first(where: { !$0.hidden })?.id
            }
            startLive()
            // Prewarm the top chats so first taps land on already-folded
            // feeds — the web's prebuild, in miniature.
            NativeFeedModelCache.shared.warm(instance: instance,
                                             threads: store.threads.filter { !$0.hidden },
                                             myUserId: store.myUserId)
        }
        .onDisappear { liveSocket?.stop() }
        // ⌘K: the active native surface is the palette's chat source (the
        // webview's lchatPaletteItems equivalent), and openThread requests
        // from the palette land here.
        .onAppear { publishPaletteChats() }
        .onChange(of: isActive) { _, active in
            if active {
                publishPaletteChats()
            } else if app.nativeChatsOwner == instance.id {
                app.nativeChats = []
                app.nativeChatsOwner = nil
            }
        }
        .onReceive(store.$threads) { _ in publishPaletteChats() }
        .onChange(of: app.nativeOpenThread) { _, id in
            guard isActive, let id, let thread = store.threads.first(where: { $0.id == id }) else { return }
            app.nativeOpenThread = nil
            selectedID = id
            store.markRead(thread)
            store.reopenIfHidden(thread)
        }
    }

    @EnvironmentObject private var app: MacAppState

    private func publishPaletteChats() {
        guard isActive else { return }
        app.nativeChatsOwner = instance.id
        app.nativeChats = store.threads.filter { !$0.hidden }.map {
            .init(id: $0.id, title: $0.title, glyph: nil)
        }
    }

    private var selectedThread: ChatThread? {
        store.threads.first { $0.id == selectedID }
    }

    @ViewBuilder private var feed: some View {
        if let thread = selectedThread, thread.isApp {
            // Mini-app threads get the app's own web interface, per-thread —
            // never the raw native event-log feed.
            AppThreadWebView(instance: instance, thread: thread,
                             myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
                .id(thread.id + "|" + thread.threadKeyB64)
        } else if let thread = selectedThread {
            let model = NativeFeedModelCache.shared.model(for: instance, thread: thread,
                                                          myUserId: store.myUserId)
            NativeFeedView(model: model,
                           thread: thread, myUserId: store.myUserId,
                           isGroup: thread.kind == "group", isActive: isActive,
                           roster: store.roster,
                           mentionAvatar: { [weak store] uid in
                               store.flatMap { s in
                                   s.roster.first { $0.user_id == uid }.flatMap(s.avatarSource(for:))
                               }
                           })
                // Key on the thread, its key AND the model's identity: a
                // re-wrapped thread or a cache-evicted-and-rebuilt model must
                // rebuild the view — @StateObject would otherwise cling to the
                // old, stopped model forever.
                .id(thread.id + "|" + thread.threadKeyB64 + "|"
                    + String(UInt(bitPattern: ObjectIdentifier(model).hashValue)))
        } else {
            VStack(spacing: 10) {
                Text(store.loading ? "Loading chats…" : (store.loadError ?? "Pick a chat."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // ---- the sidebar header (the web's side-head: name, ⋮, new chat, search)

    private var listHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(store.instanceName.isEmpty ? instance.displayName : store.instanceName)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    showNewChat = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 14, weight: .medium))
                }
                .buttonStyle(.plain)
                .help("New chat")
                .popover(isPresented: $showNewChat, arrowEdge: .bottom) {
                    NewChatPopover(store: store) { threadID in
                        showNewChat = false
                        selectedID = threadID
                    }
                }
                Menu {
                    Button("Open Web App") { useWebApp = true }
                    Divider()
                    Button("Refresh") { Task { await store.refresh() } }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 22)
            }
            // Thread search — like the web's, closed chats surface here too,
            // so search is also how a closed chat gets found and reopened.
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("Search", text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(0.06)))
        }
        .padding(EdgeInsets(top: 12, leading: 12, bottom: 8, trailing: 12))
    }

    // ---- the thread list ---------------------------------------------------

    private var visibleThreads: [ChatThread] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return store.threads.filter { !$0.hidden } }
        return store.threads.filter { $0.title.lowercased().contains(q) }
    }

    private var threadList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(visibleThreads) { thread in
                    threadRow(thread)
                }
            }
            .padding(6)
        }
    }

    private func threadRow(_ t: ChatThread) -> some View {
        Button {
            selectedID = t.id
            store.markRead(t)
            store.reopenIfHidden(t) // opening a closed chat from search reopens it
        } label: {
            HStack(spacing: 10) {
                ThreadAvatar(title: t.title, source: t.avatar)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if t.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                        }
                        Text(t.title)
                            .font(.system(size: 14, weight: t.unread ? .bold : .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if t.lastAt > 0 {
                            Text(chatDayLabel(t.lastAt) == "Today" ? chatTime(t.lastAt)
                                                                    : chatDayLabel(t.lastAt))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    HStack(spacing: 5) {
                        Text(t.preview)
                            .font(.system(size: 12, weight: t.unread ? .medium : .regular))
                            .foregroundStyle(t.unread ? .primary : .secondary)
                            .lineLimit(2, reservesSpace: true)
                        Spacer(minLength: 0)
                        if t.unread {
                            Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(t.id == selectedID ? Color.accentColor.opacity(0.16) : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(t.pinned ? "Unpin" : "Pin") { store.setPinned(t, !t.pinned) }
            if t.hidden {
                Button("Reopen") { store.setHidden(t, false) }
            } else {
                Divider()
                Button("Close") {
                    store.setHidden(t, true)
                    if selectedID == t.id {
                        selectedID = store.threads.first(where: { !$0.hidden && $0.id != t.id })?.id
                    }
                }
            }
        }
    }

    // A chat's face for the list: the decrypted group/person photo, else the
    // stable-hue initial circle (the same fallback the rail and mentions use).
    private struct ThreadAvatar: View {
        let title: String
        let source: AvatarSource?

        @State private var image: PlatformImage?

        var body: some View {
            ZStack {
                if let image {
                    Image(platform: image).resizable().scaledToFill()
                } else {
                    Circle().fill(Color(hue: Self.hue(title), saturation: 0.55, brightness: 0.78))
                    Text(title.first.map { String($0).uppercased() } ?? "?")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(Circle())
            .task(id: source?.blobID) {
                guard let source else { return }
                if let hit = BlobImageLoader.shared.cached(source.blobID) {
                    image = hit
                    return
                }
                image = await BlobImageLoader.shared.image(source)
            }
        }

        private static func hue(_ s: String) -> Double {
            var h: UInt64 = 5381
            for b in s.utf8 { h = (h &* 33) &+ UInt64(b) }
            return Double(h % 360) / 360.0
        }
    }

    // ---- live sidebar ------------------------------------------------------

    private func startLive() {
        guard liveSocket == nil, let base = instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { frame in
            // Any stored-message mutation anywhere in the instance refreshes
            // the sidebar (previews, ordering, unread) — debounced so a burst
            // is one refresh.
            guard frame.ephemeral != true,
                  ["msg", "edit", "delete"].contains(frame.type) else { return }
            scheduleRefresh()
        }
        socket?.start()
        liveSocket = socket
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            refreshPending = false
            Task { await store.refresh() }
        }
    }
}
