import LChatCore
import SwiftUI
import WebKit

// 🤖 An app thread without a native interface (Admin, webhook-monitor, member
// apps): the CHAT view is the native feed — NativeChatScreen, the same surface
// every chat uses — and only the app's own INTERFACE stays a webview, pinned
// to view:"interface". Chat never renders in a webview (the product rule:
// webviews are for custom app UI the native primitives can't express, nothing
// else); this replaced ChatView, the old whole-thread webview fallback.
//
// The registry's presentation decides the shape, mirroring the Mac's ladder
// (NativeChatView.companionSplit / appInterfacePane):
//   companion            → Chat | Interface, segmented toggle (iOS has no
//                          split, so defaultView "split" opens chat-first,
//                          exactly as ChatView read it)
//   companion, chatOnly  → just the native chat, no toggle
//   takeover             → just the interface webview, no chat at all
//   schema (fallback)    → SchemaAppScreen couldn't build its store; same
//                          companion split, with the webview as the interface
struct AppThreadScreen: View {
    let instance: SavedInstance
    let thread: ChatThread
    let store: ThreadStore

    private enum AppView: String, CaseIterable {
        case chat = "Chat"
        case interface = "Interface"
    }
    @State private var mode: AppView
    private let hasChat: Bool
    private let hasInterface: Bool
    // The app posts into its chat, the member doesn't (Admin's update stream —
    // the manifest's chatReadOnly): the native feed drops its composer.
    private let chatReadOnly: Bool

    @MainActor
    init(instance: SavedInstance, thread: ChatThread, store: ThreadStore) {
        self.instance = instance
        self.thread = thread
        self.store = store
        switch store.registry.presentation(thread.appId ?? "") {
        case .companion(let defaultView, let chatOnly, let readOnly):
            hasChat = true
            hasInterface = !chatOnly
            chatReadOnly = readOnly
            _mode = State(initialValue:
                (defaultView == "interface" && !chatOnly) ? .interface : .chat)
        case .schema(let companion):
            hasChat = companion
            hasInterface = true
            chatReadOnly = false
            _mode = State(initialValue: .interface)
        default: // .takeover; .flow routes to ElevenChatScreen before here
            hasChat = false
            hasInterface = true
            chatReadOnly = false
            _mode = State(initialValue: .interface)
        }
    }

    var body: some View {
        Group {
            switch mode {
            case .chat where hasChat:
                NativeChatScreen(instance: instance, thread: thread, store: store,
                                 readOnlyChat: chatReadOnly)
            default:
                AppInterfacePane(instance: instance, thread: thread,
                                 myUserId: store.myUserId,
                                 instanceKeyB64: store.instanceKey())
                    .navigationTitle(thread.title)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .toolbar {
            if hasChat && hasInterface {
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
            // An interface-only thread (takeover) has no chat chrome to carry
            // pin/close, so the surface offers them itself; anything with a
            // Chat view keeps them there (SchemaAppScreen's rule).
            if !hasChat {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            store.setPinned(thread, !isPinned)
                        } label: {
                            Label(isPinned ? "Unpin chat" : "Pin chat",
                                  systemImage: isPinned ? "pin.slash" : "pin")
                        }
                        Button(role: .destructive) {
                            store.setHidden(thread, true)
                            dismiss()
                        } label: {
                            Label("Close chat", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Chat options")
                }
            }
        }
    }

    @Environment(\.dismiss) private var dismiss

    private var isPinned: Bool {
        store.threads.first { $0.id == thread.id }?.pinned ?? thread.pinned
    }
}

// The app's own face: the embed page (FeedWebCache) seeded — and held — on
// view:"interface". The page can carry the whole web client, but this surface
// only ever shows the app pane; the re-asserts pin a parked or freshly booted
// page there so it can never sit on a chat view (GroupAppPane's pattern).
struct AppInterfacePane: View {
    @ObservedObject private var bridge: WebBridge
    let instance: SavedInstance
    let thread: ChatThread
    let myUserId: String
    let instanceKeyB64: String?

    @MainActor
    init(instance: SavedInstance, thread: ChatThread, myUserId: String,
         instanceKeyB64: String?) {
        self.instance = instance
        self.thread = thread
        self.myUserId = myUserId
        self.instanceKeyB64 = instanceKeyB64
        bridge = FeedWebCache.shared.bridge(for: instance, thread: thread,
                                            myUserId: myUserId,
                                            instanceKeyB64: instanceKeyB64)
    }

    var body: some View {
        ZStack {
            AppInterfaceWebView(instance: instance, thread: thread,
                                myUserId: myUserId, instanceKeyB64: instanceKeyB64)
            if !bridge.pageReady {
                WebLoadingVeil().transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: bridge.pageReady)
        .onAppear { bridge.setAppView("interface") }
        .onChange(of: bridge.pageReady) { _, ready in
            if ready { bridge.setAppView("interface") }
        }
    }
}

private struct AppInterfaceWebView: UIViewRepresentable {
    let instance: SavedInstance
    let thread: ChatThread
    let myUserId: String
    let instanceKeyB64: String?

    func makeUIView(context: Context) -> WKWebView {
        FeedWebCache.shared.webView(for: instance, thread: thread, myUserId: myUserId,
                                    instanceKeyB64: instanceKeyB64)
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
