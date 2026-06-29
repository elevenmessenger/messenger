import SwiftUI

// The home screen: every saved chat with its group name and unread count, plus a
// button to add another. Tapping one opens it.
struct ChatListView: View {
    @EnvironmentObject var app: AppState
    @State private var showAdd = false
    @State private var groupNames: [String: String] = [:]
    @State private var unread: [String: Int] = [:]

    var body: some View {
        NavigationStack {
            Group {
                if app.chats.isEmpty {
                    emptyState
                } else {
                    list
                }
            }
            .navigationTitle("Chats")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showAdd) { AddChatView() }
            .task(id: app.chats) { await refresh() }
        }
    }

    private var list: some View {
        List {
            ForEach(app.chats) { chat in
                Button { app.open(chat) } label: { row(chat) }
                    .buttonStyle(.plain)
            }
            .onDelete { offsets in
                offsets.map { app.chats[$0] }.forEach(app.remove)
            }
        }
        .refreshable { await refresh() }
    }

    private func row(_ chat: SavedChat) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(groupNames[chat.id] ?? host(chat)).font(.headline)
                Text("as \(chat.name)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let n = unread[chat.id], n > 0 {
                Text("\(n)")
                    .font(.caption.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.accentColor, in: Capsule())
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 48)).foregroundStyle(.secondary)
            Text("No chats yet").font(.title3.weight(.semibold))
            Text("Add a chat with an invite link you were sent.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showAdd = true } label: { Text("Add chat").frame(maxWidth: 220) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding()
    }

    private func host(_ chat: SavedChat) -> String {
        chat.session?.baseURL.host ?? "Chat"
    }

    // Fetch each chat's group name and unread count. The count is simply the
    // number of messages after lastSeenId — no decryption needed (or possible)
    // here, just the server's opaque count.
    private func refresh() async {
        for chat in app.chats {
            guard let s = chat.session else { continue }
            let api = LChatAPI(baseURL: s.baseURL, token: s.token)
            let name = await api.groupName()
            let count = (try? await api.messages(after: chat.lastSeenId))?.count ?? 0
            groupNames[chat.id] = name
            unread[chat.id] = count
        }
    }
}
