import SwiftUI

@main
struct LChatApp: App {
    @UIApplicationDelegateAdaptor(PushManager.self) private var push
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

// Holds the live navigation: which instance (server) is open and its ThreadStore.
// One ThreadStore at a time, swapped when the server changes, so the chat list and
// the feed observe the same store.
@MainActor
final class NavModel: ObservableObject {
    @Published var instanceID: String?
    @Published var store: ThreadStore?

    func selectInstance(_ inst: SavedInstance?) {
        guard inst?.id != instanceID else { return }
        instanceID = inst?.id
        store = inst.map { ThreadStore(instance: $0) }
    }
}

// The shell, structured like the Mac app translated to a phone: the main index is
// the active server's chat list; the top-left server button slides in an overlay
// (the Mac rail as a drawer) to switch servers or add one; tapping a chat pushes
// its feed.
struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject private var push: PushManager
    @StateObject private var nav = NavModel()
    @State private var path: [String] = [] // pushed thread ids
    @State private var showServers = false
    @State private var showAdd = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let store = nav.store {
                    ThreadListView(store: store, path: $path, showServers: $showServers)
                } else {
                    noServers
                }
            }
        }
        .overlay { drawer }
        .sheet(isPresented: $showAdd) {
            AddInstanceView(onAdded: select)
        }
        .onAppear {
            if nav.instanceID == nil { nav.selectInstance(app.instances.first) }
            // Someone with chats wants to hear about them (no-op without the
            // push entitlement; asks permission the first time).
            if !app.instances.isEmpty { push.enablePush() }
        }
        // A tapped notification lands in its chat: the shared key store knows
        // which instance the thread belongs to.
        .onReceive(NotificationCenter.default.publisher(for: PushManager.openThread)) { note in
            guard let threadID = note.object as? String else { return }
            if let entry = SharedThreadKeys.lookup(threadID: threadID),
               let inst = app.instances.first(where: { $0.origin == entry.origin }) {
                if nav.instanceID != inst.id {
                    path = []
                    nav.selectInstance(inst)
                }
                if path.last != threadID { path.append(threadID) }
            }
        }
    }

    private func select(_ inst: SavedInstance) {
        path = [] // pushed chats belong to the previous server
        nav.selectInstance(inst)
        // First join included: ask for notification permission the moment there's
        // a chat worth hearing about, and (re)register this instance.
        push.enablePush()
        push.subscribeNewInstance(inst)
        withAnimation(.easeOut(duration: 0.2)) { showServers = false }
    }

    @ViewBuilder private var drawer: some View {
        ZStack(alignment: .leading) {
            if showServers {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showServers = false } }
                    .transition(.opacity)
                ServerDrawer(
                    activeID: nav.instanceID,
                    onSelect: select,
                    onAdd: {
                        showServers = false
                        showAdd = true
                    }
                )
                .transition(.move(edge: .leading))
            }
        }
        .animation(.easeOut(duration: 0.22), value: showServers)
    }

    private var noServers: some View {
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text("No chats yet").font(.headline)
            Text("Add one with an invite link you were sent.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showAdd = true } label: { Text("Add a chat").frame(maxWidth: 220) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding()
    }
}
