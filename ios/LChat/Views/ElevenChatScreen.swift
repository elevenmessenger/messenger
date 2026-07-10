import SwiftUI
import LChatCore

// 🤖 iOS host for Eleven's native onboarding conversation (setup / welcome):
// owns the model's lifecycle and wires the finish chips' thread hop into the
// navigation path. Models are cached per thread so leaving and returning
// resumes the same run (the flow itself also resumes from recorded state).
struct ElevenChatScreen: View {
    let instance: SavedInstance
    let thread: ChatThread
    @ObservedObject var store: ThreadStore
    @Binding var path: [Route]
    @State private var model: ElevenConversationModel?
    @ScaledMetric(relativeTo: .body) private var chatFontSize: CGFloat = 17
    @AppStorage("nativeTheme") private var themeName = "classic"

    var body: some View {
        Group {
            if let model {
                ElevenChatView(model: model, theme: .named(themeName))
                    .environment(\.chatFontSize, chatFontSize)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(thread.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard model == nil else { return }
            let m = ElevenConversationCache.shared.model(for: instance, thread: thread,
                                                         myUserId: store.myUserId)
            m?.openThread = { id in path.append(.thread(id)) }
            m?.openAdmin = {
                Task { @MainActor in
                    if let id = await store.openOrCreateAppThread(app: "admin", title: "Admin") {
                        path.append(.thread(id))
                    }
                }
            }
            m?.start(roster: store.roster, threads: store.threads)
            model = m
        }
    }
}
