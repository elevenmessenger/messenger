import LChatCore
import SwiftUI

// 🤖 A tapped banner to an admin: the space it came from, then what it's about.
// Release notes are in Admin's chat, with the one that was tapped among them.
// Anything else is on a page of Admin.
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
        if let page = banner.page {
            path = [.chats, .admin(.home)] + (page == .home ? [] : [.admin(page)])
            return
        }
        Task {
            guard let admin = await store.adminThread(), nav.store === store else { return }
            Task { await AdminNotes.bring(inst, thread: admin, myUserId: store.myUserId, from: banner.note) }
            if path.last != .thread(admin.id) { path = [.chats, .thread(admin.id)] }
        }
    }
}
