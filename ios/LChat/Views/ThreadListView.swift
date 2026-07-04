import SwiftUI

// The main index: the active server's chats (DMs, groups, Notes), each with a
// decrypted name + last-message preview. Tapping one pushes its feed; the top-left
// server button slides in the server drawer (see RootView). The ThreadStore does
// the native ECIES unwrap + preview decryption; this view is just presentation.
struct ThreadListView: View {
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
    private var visibleThreads: [Thread] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.threads.filter { !$0.hidden } }
        return store.threads.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            ForEach(visibleThreads) { t in
                NavigationLink(value: t.id) { row(t) }
                    // Swipe a row to close (hide) the chat — the list mirror of the
                    // in-chat menu's "Close chat". It stays findable via search.
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.setHidden(t, true)
                        } label: {
                            Label("Close", systemImage: "xmark.circle")
                        }
                    }
            }
        }
        .listStyle(.plain)
        .scrollDisabled(lockScroll)
        .searchable(text: $search, prompt: "Search chats")
        .overlay { if store.loading && store.threads.isEmpty { ProgressView() } }
        .overlay { if !store.loading && store.threads.isEmpty { empty } }
        .overlay {
            if !store.threads.isEmpty && visibleThreads.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showServers = true } label: {
                    Avatar(name: store.instanceName.isEmpty ? store.instance.displayName : store.instanceName,
                           size: 30)
                }
                .accessibilityLabel("Servers")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("New chat")
            }
        }
        .sheet(isPresented: $showNew) {
            NewChatView(store: store) { newID in path.append(newID) }
        }
        .navigationDestination(for: String.self) { id in
            ThreadDestination(store: store, id: id)
        }
        .refreshable { await load() }
        // Keyed on the instance: when the store swaps in place (switching server),
        // SwiftUI reuses this view, so an un-keyed .task would not re-fire and the new
        // server's chats would never load.
        .task(id: store.instance.id) { await load() }
    }

    private func row(_ t: Thread) -> some View {
        HStack(spacing: 12) {
            Avatar(name: t.title, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(t.title).font(.headline).lineLimit(1)
                    Spacer()
                    HStack(spacing: 4) {
                        if t.pinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Pinned")
                        }
                        if t.lastAt > 0 {
                            Text(relTime(t.lastAt)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text(t.preview.isEmpty ? " " : t.preview)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if t.unread {
                        Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    }
                }
            }
        }
        .padding(.vertical, 4)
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

    private func load() async {
        await store.refresh()
        app.note(id: store.instance.id, myUserId: store.myUserId, groupName: store.instanceName)
        // Warm the top chats' feed webviews off-screen so tapping one attaches an
        // already-rendered feed — the native mirror of the web's prebuild.
        FeedWebCache.shared.warm(instance: store.instance,
                                 threads: Array(store.threads.prefix(FeedWebCache.prewarmCount)),
                                 myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
    }
}

// Resolves a pushed thread id against the (observed) store, tolerating the store
// still loading — a notification tap routes here before the fresh ThreadStore has
// fetched anything, and bailing to "not found" on that race strands the tap.
struct ThreadDestination: View {
    @ObservedObject var store: ThreadStore
    let id: String

    var body: some View {
        if let t = store.threads.first(where: { $0.id == id }) {
            ChatView(instance: store.instance, thread: t, store: store,
                     myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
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
}

// A compact "last activity" label — mirrors relTime in web/static/chat.js.
private func relTime(_ sec: Int64) -> String {
    guard sec > 0 else { return "" }
    let d = Date(timeIntervalSince1970: TimeInterval(sec))
    let cal = Calendar.current
    if cal.isDateInToday(d) {
        return d.formatted(date: .omitted, time: .shortened)
    }
    if cal.isDateInYesterday(d) { return "Yesterday" }
    if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 7 {
        return d.formatted(.dateTime.weekday(.abbreviated))
    }
    return d.formatted(.dateTime.day().month(.twoDigits))
}
