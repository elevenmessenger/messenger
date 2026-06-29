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

// Owns the persisted session and switches between the join screen and the chat.
final class AppState: ObservableObject {
    @Published var session: Session?

    init() {
        session = SessionStore.load()
    }

    func join(_ session: Session) {
        SessionStore.save(session)
        self.session = session
    }

    func leave() {
        // ChatStore.leave() has already cleared the Keychain.
        session = nil
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        if let session = app.session {
            ChatView(session: session)
                .id(session.token)   // rebuild the store if the chat changes
        } else {
            JoinView()
        }
    }
}
