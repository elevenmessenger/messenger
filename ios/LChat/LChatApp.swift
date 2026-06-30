import SwiftUI

@main
struct LChatApp: App {
    @StateObject private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}

// Owns the persisted list of chats and which one (if any) is open.
final class AppState: ObservableObject {
    @Published var chats: [SavedChat]
    @Published var current: SavedChat?   // nil = showing the chat list

    init() {
        var saved = ChatsStore.load()
        // Migrate an old single-session install into the list, once.
        if saved.isEmpty, let old = SessionStore.load() {
            let url = "\(old.origin)/join/\(old.token)#k=\(old.keyB64)"
            saved = [SavedChat(url: url, name: old.name)]
            ChatsStore.save(saved)
            SessionStore.clear()
        }
        chats = saved
    }

    func open(_ chat: SavedChat) { current = chat }

    /// Back to the list. The chat's lastSeenId (so far) clears its unread badge.
    func close(lastSeenId: Int64) {
        if let cur = current, let i = chats.firstIndex(where: { $0.id == cur.id }) {
            chats[i].lastSeenId = max(chats[i].lastSeenId, lastSeenId)
            ChatsStore.save(chats)
        }
        current = nil
    }

    /// Add a chat (or update the screen name if it's already saved) and open it.
    func add(url: String, name: String) {
        let chat = SavedChat(url: url, name: name)
        if let i = chats.firstIndex(where: { $0.token != nil && $0.token == chat.token }) {
            chats[i].name = name
            ChatsStore.save(chats)
            current = chats[i]
        } else {
            chats.append(chat)
            ChatsStore.save(chats)
            current = chat
        }
    }

    func remove(_ chat: SavedChat) {
        chats.removeAll { $0.id == chat.id }
        ChatsStore.save(chats)
    }

    /// Persist the session resolved by the webview's join flow (new-format,
    /// server-blind invites), so later opens skip the join screen and the title can
    /// fetch the group name. The webview already holds the live session in its
    /// localStorage; this just mirrors it natively.
    func resolveSession(token: String, key: String, name: String, for chat: SavedChat) {
        guard let i = chats.firstIndex(where: { $0.id == chat.id }) else { return }
        chats[i].claimedToken = token
        chats[i].claimedKey = key
        if !name.isEmpty { chats[i].name = name }
        ChatsStore.save(chats)
        // Refresh the open chat so the view picks up the now-resolved session
        // (without recreating the WKWebView — it's already showing the feed).
        if current?.id == chat.id { current = chats[i] }
    }

    func setName(_ name: String, for chat: SavedChat) {
        guard let i = chats.firstIndex(where: { $0.id == chat.id }) else { return }
        chats[i].name = name
        ChatsStore.save(chats)
    }

    func markSeen(_ id: Int64, in chat: SavedChat) {
        guard let i = chats.firstIndex(where: { $0.id == chat.id }) else { return }
        if id > chats[i].lastSeenId {
            chats[i].lastSeenId = id
            ChatsStore.save(chats)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        if let current = app.current {
            ChatView(chat: current)
                .id(current.id)   // rebuild the store when switching chats
        } else {
            ChatListView()
        }
    }
}
