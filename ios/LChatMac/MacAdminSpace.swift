import LChatCore
import SwiftUI

// 🤖 One space's Admin on the Mac, inside Settings. The pages themselves are
// shared with the iPhone (LChatCore AdminPages).
struct MacAdminSpace: View {
    let instance: SavedInstance
    @ObservedObject var store: ThreadStore
    @EnvironmentObject var app: MacAppState
    @ObservedObject private var route = MacSettingsRoute.shared
    @ObservedObject private var model: AdminModel
    @State private var inviting = false

    init(instance: SavedInstance, store: ThreadStore) {
        self.instance = instance
        self.store = store
        model = .shared(for: store)
    }

    private var name: String { app.pickerLabel(for: instance) }
    private var chat: SavedChat? { app.chats.first { $0.origin?.absoluteString == instance.origin } }

    var body: some View {
        NavigationStack(path: $route.path) {
            page(.home).navigationDestination(for: AdminPlace.self) { page($0) }
        }
        .sheet(isPresented: $inviting) { InviteSomeoneSheet(store: store) }
        // The rail and the menus have a name and photo of their own.
        .onChange(of: model.store.instanceName) { _, now in if let chat, !now.isEmpty { app.names[chat.id] = now } }
        .onChange(of: model.photo) { _, now in
            switch now {
            case .unread: break
            case .absent: if let chat { app.avatars[chat.id] = nil }
            case .there(let bytes): if let chat, let image = NSImage(data: bytes) { app.avatars[chat.id] = image }
            }
        }
        .onChange(of: model.waitingCount) { _, n in AdminSpaces.shared.note(instance.id, waiting: n) }
        .onChange(of: model.state) { _, now in
            if now == .ready { AdminSpaces.shared.note(instance.id, waiting: model.waitingCount) }
        }
    }

    @ViewBuilder private func page(_ place: AdminPlace) -> some View {
        switch place {
        case .home: pages(.home) // its title is the space's name
        case .topic(.people), .topic(.invites):
            pages(place).navigationSubtitle(name).toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Invite someone", systemImage: "person.badge.plus") { inviting = true }
                }
            }
        default: pages(place).navigationSubtitle(name)
        }
    }

    private func pages(_ place: AdminPlace) -> some View {
        AdminPages(model: model, place: place, home: name, open: { route.path.append($0) },
                   openChat: { app.openChat($0, in: instance) },
                   leave: { if route.path.last == place { route.path.removeLast() } }) { p, size in
            NativeChatView.ThreadAvatar(title: p.name.isEmpty ? "?" : p.name, source: store.photo(of: p), size: size)
        }
    }
}

// 🤖 Admin's own thread in the main window: its first page, each line of which
// opens in Settings, so there's one place for it all.
struct MacAdminPane: View {
    let store: ThreadStore
    @ObservedObject private var model: AdminModel

    init(store: ThreadStore) {
        self.store = store
        model = .shared(for: store)
    }

    var body: some View {
        // The window keeps its own name.
        AdminPages(model: model, place: .home, home: "Eleven", open: { MacSettingsRoute.shared.show(.space(store.instance.id), at: $0) },
                   openChat: { _ in }, leave: {}) { _, _ in EmptyView() }
    }
}

extension MacAppState {
    /// The name the rail has for it, which is the space's own as last read.
    func pickerLabel(for instance: SavedInstance) -> String {
        chats.first { $0.origin?.absoluteString == instance.origin }.map(pickerLabel) ?? instances.pickerLabel(for: instance)
    }

    /// A chat in the main window, from another one.
    @MainActor func openChat(_ thread: String, in instance: SavedInstance) {
        if let chat = chats.first(where: { $0.origin?.absoluteString == instance.origin }) { selection = chat.id }
        nativeOpenThread = thread
        SpaceWindows.shared.window(of: self)?.makeKeyAndOrderFront(nil)
    }
}
