import SwiftUI
import LChatCore

// 🤖 Mac host for Eleven's native onboarding conversation (setup / welcome):
// the takeover pane NativeChatView routes these app-threads to. The finish
// chips' thread hop selects the target in the sidebar.
struct ElevenConversationPane: View {
    let instance: SavedInstance
    let thread: ChatThread
    @ObservedObject var store: ThreadStore
    @Binding var selectedID: String?
    @EnvironmentObject private var app: MacAppState
    @State private var model: ElevenConversationModel?
    @AppStorage(ChatTextSize.key) private var chatTextSize = ChatTextSize.defaultSize
    @AppStorage("nativeTheme") private var themeName = "classic"

    var body: some View {
        Group {
            if let model {
                ElevenChatView(model: model, theme: .named(themeName))
                    .environment(\.chatFontSize, CGFloat(ChatTextSize.snap(chatTextSize)))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            guard model == nil else { return }
            let m = ElevenConversationCache.shared.model(for: instance, thread: thread,
                                                         myUserId: store.myUserId)
            m?.openThread = { id in selectedID = id }
            m?.openAdmin = {
                Task { @MainActor in
                    if let id = await store.openOrCreateAppThread(app: "admin", title: "Admin") {
                        selectedID = id
                    }
                }
            }
            // Outgoing payloads stamp the SavedInstance's name — persist a
            // flow rename, the way MacSettingsView persists a manual one.
            m?.onNameSet = { name in
                app.noteIdentity(origin: instance.origin, token: instance.deviceToken,
                                 name: name, userPub: instance.userPub, userPriv: instance.userPriv)
            }
            m?.start(roster: store.roster, threads: store.threads)
            model = m
        }
    }
}
