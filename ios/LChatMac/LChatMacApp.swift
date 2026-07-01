import SwiftUI

// A genuinely native macOS app — NOT Mac Catalyst. The window, sidebar, toolbar
// and menu bar are real AppKit-backed SwiftUI, so scrolling, the title bar and the
// menu bar feel like a Mac app instead of an iPad app in a window.
//
// The message feed + composer are still the existing web client (chat.js) loaded
// in a WKWebView (see ChatFeedWebView): reused as-is, so all rendering and — the
// load-bearing part — all encryption stay in the one audited web layer. This is
// the "native chrome around the web feed" spike, minus Catalyst.
@main
struct LChatMacApp: App {
    @StateObject private var app = MacAppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .frame(minWidth: 820, minHeight: 560)
        }
        // Hide the title bar so the feed runs to the top; the web header is made
        // draggable via an injected script (see ChatFeedWebView), and the top of the
        // rail drags via the system title-bar region. No title, toolbar, or toggle.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1160, height: 820)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Chat…") { app.showAdd = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            // ⌘1…⌘9 jump straight to a server, like browser/Slack tabs.
            CommandMenu("Servers") {
                Button("Quick Switch…") { app.showPalette = true }
                    .keyboardShortcut("k", modifiers: .command)
                Divider()
                ForEach(Array(app.chats.prefix(9).enumerated()), id: \.element.id) { index, chat in
                    Button(app.serverName(chat)) { app.selection = chat.id }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
        }
    }
}

// The saved chats (each a separate lchat instance) and which one is selected.
// Mirrors the iOS AppState, trimmed to what the Mac shell needs.
final class MacAppState: ObservableObject {
    @Published var chats: [SavedChat]
    @Published var selection: SavedChat.ID?
    @Published var showAdd = false
    @Published var showPalette = false
    // Fetched group names (chat id -> name), shared by the rail and the ⌘K palette.
    @Published var names: [String: String] = [:]

    init() {
        chats = MacChatsStore.load()
        selection = chats.first?.id
    }

    var selected: SavedChat? { chats.first { $0.id == selection } }

    // The instance's display name: fetched group name, else the host from the invite
    // URL (works for new-format links where `session` is nil).
    func serverName(_ chat: SavedChat) -> String {
        names[chat.id] ?? chat.origin?.host ?? "Chat"
    }

    // The screen name is entered in the web join flow (and editable later in the
    // profile), so adding a chat only needs its link.
    func add(url: String) {
        let chat = SavedChat(url: url, name: "")
        // De-dupe by token so re-adding an instance just re-selects it.
        if let i = chats.firstIndex(where: { $0.token != nil && $0.token == chat.token }) {
            selection = chats[i].id
        } else {
            chats.append(chat)
            selection = chat.id
        }
        MacChatsStore.save(chats)
    }

    func remove(_ chat: SavedChat) {
        chats.removeAll { $0.id == chat.id }
        if selection == chat.id { selection = chats.first?.id }
        MacChatsStore.save(chats)
    }
}

// The Mac scaffold persists its server list to a JSON file in Application Support
// rather than the Keychain. Ad-hoc code signing (no identity on this machine)
// re-signs on every rebuild, which invalidates the Keychain item's ACL and makes
// macOS re-prompt for access on each launch. A file avoids that. Acceptable
// trade-off here: the app is non-sandboxed + ad-hoc, the real session keys already
// live in the webview's own on-disk store, and the saved invite URLs are new-format
// one-time secrets that are spent after joining. A ship build with a real signing
// identity should switch back to the Keychain (ChatsStore).
enum MacChatsStore {
    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lchat", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("servers.json")
    }

    static func load() -> [SavedChat] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SavedChat].self, from: data)) ?? []
    }

    static func save(_ chats: [SavedChat]) {
        guard let data = try? JSONEncoder().encode(chats) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
