import LChatCore
import SwiftUI

// 🤖 A tapped banner to an admin: the space it came from, then its Admin app.
// Release notes open on the Chat view, with the note that was tapped in it.
// Anything else opens where Admin always does.
struct AdminBannerTap: ViewModifier {
    @ObservedObject var app: AppState
    let nav: NavModel
    @ObservedObject var push: PushManager
    @Binding var path: [Route]
    @Binding var currentSpaceID: String?
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onAppear(perform: go)
            .onChange(of: push.pendingAdminBanner) { _, _ in go() }
            .onChange(of: phase) { _, _ in go() } // a tap can land before the app is active
    }

    private func go() {
        guard phase == .active, let banner = push.pendingAdminBanner else { return }
        push.pendingAdminBanner = nil
        guard let inst = banner.space(in: app.instances, open: nav.store?.instance) else { return }
        if nav.instanceID != inst.id { nav.selectInstance(inst) }
        currentSpaceID = inst.id
        let store = nav.threadStore(for: inst)
        Task {
            guard let admin = await store.adminThread(), nav.store === store else { return }
            if banner.isNotes {
                AppThreadScreen.chatWanted = admin.id
                Task { await AdminNotes.bring(inst, thread: admin, myUserId: store.myUserId, from: banner.note) }
            }
            if path.last == .thread(admin.id) {
                NotificationCenter.default.post(name: .lchatChatWanted, object: nil)
            } else {
                path = [.chats, .thread(admin.id)]
            }
        }
    }
}

extension Notification.Name {
    /// AppThreadScreen.chatWanted was set for a chat that may be on screen.
    static let lchatChatWanted = Notification.Name("lchatChatWanted")
}
