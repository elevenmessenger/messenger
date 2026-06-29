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
