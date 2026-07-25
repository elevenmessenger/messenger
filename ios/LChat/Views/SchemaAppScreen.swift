import SwiftUI
import LChatCore

// 🤖 The native surface for a schema-described app thread (To-do, Reminders):
// the Interface view is SchemaAppView — native components assembled from the
// app's schema — with the companion Chat view (the same DM-with-the-app the
// web offers) one segment away, rendered by the native feed. The webview is
// out of the loop entirely for these apps; apps without a schema get the
// same split from AppThreadScreen, with a webview only as the Interface.
struct SchemaAppScreen: View {
    let instance: SavedInstance
    let thread: ChatThread
    @ObservedObject var store: ThreadStore
    let schemaStore: SchemaAppStore

    private enum AppView: String, CaseIterable {
        case chat = "Chat"
        case interface = "Interface"
    }
    // The Interface IS the app (the web's takeover default); Chat is the
    // companion conversation, one tap away.
    @State private var mode: AppView = .interface
    // Passed through to the companion chat: its profile cards hop threads.
    @Binding private var path: [Route]

    init?(instance: SavedInstance, thread: ChatThread, store: ThreadStore,
          path: Binding<[Route]>) {
        guard let schemaStore = SchemaAppStoreCache.shared.store(for: instance, thread: thread,
                                                                 myUserId: store.myUserId) else { return nil }
        self.instance = instance
        self.thread = thread
        self.store = store
        self.schemaStore = schemaStore
        self._path = path
    }

    var body: some View {
        Group {
            switch mode {
            case .chat:
                NativeChatScreen(instance: instance, thread: thread, store: store, path: $path)
            case .interface:
                SchemaAppView(store: schemaStore)
                    .navigationTitle(thread.title)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $mode) {
                    ForEach(AppView.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }
        }
    }
}
