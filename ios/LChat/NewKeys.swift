import LChatCore
import SwiftUI

// 🤖 A space already on this phone getting another key or token while the app is
// up: from the person's saved list, once the space has turned this phone away
// (SpaceKeys), or from joining again here.
struct NewKeys: ViewModifier {
    @ObservedObject var app: AppState
    let nav: NavModel
    let push: PushManager
    @Binding var path: [Route]
    let pullHome: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: SpaceKeys.tokenRefused)) { _ in
                pullHome() // the list may hold a key that works
            }
            .onChange(of: tokens) { old, new in
                for inst in app.instances where old[inst.id] != nil && old[inst.id] != new[inst.id] {
                    push.subscribeNewInstance(inst) // the old token's notifications stopped with it
                    Task {
                        guard let store = await nav.renew(inst) else { return }
                        await store.refresh()
                        guard nav.store === store else { return }
                        path = NavModel.still(path, in: store.threads)
                    }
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
    func renew(_ inst: SavedInstance) async -> ThreadStore? {
        guard instanceID == inst.id, store?.instance.deviceToken != inst.deviceToken else { return nil }
        let fresh = threadStore(for: inst)
        await fresh.hydrate()
        guard instanceID == inst.id, fresh === threadStore(for: inst) else { return nil }
        store = fresh
        return fresh
    }

    /// What can stay open. Someone removed and invited back is a new member,
    /// and their old chats aren't theirs any more: a message typed in one
    /// would go nowhere. An empty list is one that couldn't be read.
    static func still(_ path: [Route], in threads: [ChatThread]) -> [Route] {
        guard !threads.isEmpty else { return path }
        let ids = Set(threads.map(\.id))
        return Array(path.prefix { if case .thread(let id) = $0 { ids.contains(id) } else { true } })
    }
}
