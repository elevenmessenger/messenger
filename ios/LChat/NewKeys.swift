import LChatCore
import SwiftUI

// 🤖 A space already on this phone getting another key or token while the app is
// up: from the person's saved list, once the space has turned this phone away
// (SpaceKeys), or from joining again here.
struct NewKeys: ViewModifier {
    @ObservedObject var app: AppState
    let nav: NavModel
    let push: PushManager
    let pullHome: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: SpaceKeys.tokenRefused)) { _ in
                pullHome() // the list may hold a key that works
            }
            .onChange(of: tokens) { old, new in
                for inst in app.instances where old[inst.id] != nil && old[inst.id] != new[inst.id] {
                    push.subscribeNewInstance(inst) // the old token's notifications stopped with it
                    Task { await nav.renew(inst) }
                }
            }
    }

    private var tokens: [String: String] {
        Dictionary(app.instances.map { ($0.id, $0.deviceToken) }, uniquingKeysWith: { a, _ in a })
    }
}

extension AppState: SpaceHolder {
    func rekey(_ next: [SavedInstance]) {
        instances = next
        InstancesStore.save(next)
    }
}

extension NavModel {
    /// The open space, on its new token. The chats kept on this phone are in
    /// place before the swap, so the list and an open chat stay on screen.
    func renew(_ inst: SavedInstance) async {
        guard instanceID == inst.id, store?.instance.deviceToken != inst.deviceToken else { return }
        let fresh = threadStore(for: inst)
        await fresh.hydrate()
        guard instanceID == inst.id, fresh === threadStore(for: inst) else { return }
        store = fresh
    }
}
