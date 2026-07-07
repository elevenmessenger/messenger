import LChatCore
import SwiftUI

// The main index: the active server's chats (DMs, groups, Notes), each with a
// decrypted name + last-message preview. Tapping one pushes its feed; the top-left
// server button slides in the server drawer (see RootView). The ThreadStore does
// the native ECIES unwrap + preview decryption; this view is just presentation.
struct ThreadListView: View {
    @AppStorage("nativeFeedIOS") private var nativeFeedIOS = false
    @State private var showSettings = false
    @EnvironmentObject var app: AppState
    @ObservedObject var store: ThreadStore
    @Binding var path: [String]
    @Binding var showServers: Bool
    // Freezes this list's scroll while a finger that might be opening the drawer
    // is down, so the panel slides in without the list scrolling under it.
    var lockScroll: Bool = false
    @State private var showNew = false
    @State private var search = ""

    // Mirrors renderThreadList in web/static/chat.js: a search reveals everything
    // that matches (so a closed chat can be found and reopened), while the default
    // list hides closed (hidden) chats. Case-insensitive match on the chat name.
    private var visibleThreads: [ChatThread] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.threads.filter { !$0.hidden } }
        return store.threads.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    // The active server's name (falls back to the host until the group name loads).
    private var serverTitle: String {
        store.instanceName.isEmpty ? store.instance.displayName : store.instanceName
    }

    var body: some View {
        // A UIKit UICollectionView list, not SwiftUI's List — see ThreadListCollection
        // for why (stock UITableView row highlight that SwiftUI's List can't match).
        ThreadListCollection(
            threads: visibleThreads,
            lockScroll: lockScroll,
            onSelect: { path.append($0) },
            onClose: { store.setHidden($0, true) },
            onPin: { store.setPinned($0, !$0.pinned) },
            onToggleUnread: { $0.unread ? store.markRead($0) : store.markUnread($0) },
            onRefresh: { await load() }
        )
        // Extend under the nav bar (and home indicator) so the list scrolls *behind*
        // the frosted bar; the collection view's automatic content inset still rests
        // the first row below the bar, and setContentScrollView frosts it once scrolled.
        .ignoresSafeArea(edges: [.top, .bottom])
        .searchable(text: $search, prompt: "Search chats")
        .overlay { if store.loading && store.threads.isEmpty { ProgressView() } }
        .overlay { if !store.loading && store.threads.isEmpty { empty } }
        .overlay {
            if !store.threads.isEmpty && visibleThreads.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle(serverTitle) // backs the chat screen's back button
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showServers = true } label: {
                    Avatar(name: serverTitle, size: 30, photo: app.serverAvatars[store.instance.id])
                }
                .accessibilityLabel("Servers")
            }
            // Centered two-line title: server name over its host (the NetNewsWire
            // pattern). A large collapsing title doesn't work over the UIKit list.
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(serverTitle).font(.headline).lineLimit(1)
                    Text(store.instance.hostLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("New chat")
            }
            // Per-server settings (profile name, theme) — the cog beside search.
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Server settings")
            }
        }
        .sheet(isPresented: $showNew) {
            NewChatView(store: store) { newID in path.append(newID) }
        }
        .sheet(isPresented: $showSettings) {
            ServerSettingsSheet(store: store)
        }
        .navigationDestination(for: String.self) { id in
            ThreadDestination(store: store, id: id)
        }
        // Pull-to-refresh lives on the UIKit collection view (ThreadListCollection),
        // not SwiftUI's .refreshable, since the scroll view is now UIKit's.
        // Keyed on the instance: when the store swaps in place (switching server),
        // SwiftUI reuses this view, so an un-keyed .task would not re-fire and the new
        // server's chats would never load.
        .task(id: store.instance.id) { await load() }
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
        if nativeFeedIOS {
            NativeFeedModelCache.shared.warm(instance: store.instance,
                                             threads: store.threads.filter { !$0.hidden },
                                             myUserId: store.myUserId)
        } else {
            FeedWebCache.shared.warm(instance: store.instance,
                                     threads: Array(store.threads.prefix(FeedWebCache.prewarmCount)),
                                     myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
        }
    }
}

// Resolves a pushed thread id against the (observed) store, tolerating the store
// still loading — a notification tap routes here before the fresh ThreadStore has
// fetched anything, and bailing to "not found" on that race strands the tap.
struct ThreadDestination: View {
    @ObservedObject var store: ThreadStore
    let id: String
    // iOS adoption of the native feed (docs/native-chat.md), behind the server
    // drawer's "Native chat (beta)" toggle — the webview ChatView stays the
    // default until parity.
    @AppStorage("nativeFeedIOS") private var nativeFeedIOS = false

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
        // Mini-app threads always take the webview surface — the app's own
        // interface — whatever the native-feed flag says.
        if nativeFeedIOS, !t.isApp {
            NativeChatScreen(instance: store.instance, thread: t, store: store)
        } else {
            ChatView(instance: store.instance, thread: t, store: store,
                     myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
        }
    }
}
