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

// Owns the persisted list of instances (workspaces). Each instance carries its own
// keypair; the list lives in the Keychain (InstancesStore).
final class AppState: ObservableObject {
    @Published var instances: [SavedInstance]

    init() { instances = InstancesStore.load() }

    /// Add a new instance, or replace one with the same id (re-join).
    func add(_ inst: SavedInstance) {
        if let i = instances.firstIndex(where: { $0.id == inst.id }) {
            instances[i] = inst
        } else {
            instances.append(inst)
        }
        InstancesStore.save(instances)
    }

    func remove(_ inst: SavedInstance) {
        instances.removeAll { $0.id == inst.id }
        InstancesStore.save(instances)
    }

    /// Persist resolved fields discovered after first load (our user id, group name).
    func note(id: String, myUserId: String? = nil, groupName: String? = nil) {
        guard let i = instances.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if let uid = myUserId, !uid.isEmpty, instances[i].myUserId != uid {
            instances[i].myUserId = uid; changed = true
        }
        if let name = groupName, !name.isEmpty, instances[i].groupName != name {
            instances[i].groupName = name; changed = true
        }
        if changed { InstancesStore.save(instances) }
    }
}

// Holds the live navigation: which instance is open (and its ThreadStore) and which
// thread is selected. One ThreadStore at a time, swapped when the instance changes,
// so the thread column and the feed observe the same store.
@MainActor
final class NavModel: ObservableObject {
    @Published var instanceID: String?
    @Published var threadID: String?
    @Published var store: ThreadStore?

    func selectInstance(_ inst: SavedInstance?) {
        guard inst?.id != instanceID else { return }
        instanceID = inst?.id
        threadID = nil
        store = inst.map { ThreadStore(instance: $0) }
    }
}

// The three-pane shell: instances (switcher) → threads (sidebar) → feed. On iPhone
// these collapse into a push stack; on iPad/Mac they sit side by side.
struct RootView: View {
    @EnvironmentObject var app: AppState
    @StateObject private var nav = NavModel()
    @State private var columns: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            InstanceSidebar(selectedID: Binding(
                get: { nav.instanceID },
                set: { id in nav.selectInstance(app.instances.first { $0.id == id }) }
            ))
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } content: {
            if let store = nav.store {
                ThreadListView(store: store, threadID: $nav.threadID)
                    .navigationSplitViewColumnWidth(min: 280, ideal: 340)
            } else {
                ContentUnavailableView("No workspace", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Pick a workspace on the left, or add one."))
            }
        } detail: {
            if let store = nav.store {
                DetailPane(store: store, threadID: nav.threadID)
            } else {
                ContentUnavailableView("No chat", systemImage: "bubble.left",
                                       description: Text("Pick a chat to open it."))
            }
        }
        .onAppear {
            if nav.instanceID == nil { nav.selectInstance(app.instances.first) }
        }
    }
}

// The feed column: resolves the selected thread from the (observed) store and hands
// it to ChatView, so it updates as the store loads (e.g. once the instance key for
// avatars arrives).
private struct DetailPane: View {
    @ObservedObject var store: ThreadStore
    let threadID: String?

    var body: some View {
        if let id = threadID, let thread = store.threads.first(where: { $0.id == id }) {
            ChatView(instance: store.instance, thread: thread,
                     myUserId: store.myUserId, instanceKeyB64: store.instanceKey())
                .id(store.instance.id + "|" + thread.id) // fresh webview per thread
        } else {
            ContentUnavailableView("No chat", systemImage: "bubble.left",
                                   description: Text("Pick a chat to open it."))
        }
    }
}
