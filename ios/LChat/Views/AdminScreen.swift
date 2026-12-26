import LChatCore
import SwiftUI

// 🤖 One page of a space's Admin on the iPhone, pushed like any other screen.
// The first page, People, Invites and links, Reports, Name and photo, Apps and bots, Server and
// what's in them are native (LChatCore AdminPages). The topics that aren't yet
// show the panel the web draws for Admin's own thread.
struct AdminScreen: View {
    @ObservedObject var store: ThreadStore
    let place: AdminPlace
    @Binding var path: [Route]
    @EnvironmentObject private var app: AppState
    @State private var inviting = false

    var body: some View {
        switch place {
        case .topic(let topic) where !topic.isNative:
            panel.navigationTitle(topic.title).navigationBarTitleDisplayMode(.inline)
        default:
            AdminPages(model: .shared(for: store), place: place, open: { path.append(.admin($0)) },
                       openChat: { path = [.chats, .thread($0)] },
                       leave: { if path.last == .admin(place) { path.removeLast() } }) { p, size in
                Avatar(name: p.name.isEmpty ? "?" : p.name, size: size, source: store.photo(of: p))
            }
            .navigationBarTitleDisplayMode(place == .home ? .large : place == .repair ? .inline : .automatic) // that one is too long to be large
            .toolbar {
                if place == .topic(.people) || place == .topic(.invites) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Invite someone", systemImage: "person.badge.plus") { inviting = true }
                    }
                }
            }
            // The list of spaces has a photo of its own.
            .onReceive(AdminModel.shared(for: store).$photo) { now in
                switch now {
                case .unread: break
                case .absent: app.serverAvatars[store.instance.id] = nil
                case .there(let bytes): if let image = UIImage(data: bytes) { app.serverAvatars[store.instance.id] = image }
                }
            }
            .sheet(isPresented: $inviting) {
                NavigationStack {
                    InviteSomeoneView(store: store) { _ in inviting = false }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Done") { inviting = false } }
                        }
                }
            }
        }
    }

    @ViewBuilder private var panel: some View {
        if let thread = store.threads.first(where: { $0.appId == "admin" }) {
            AppInterfacePane(instance: store.instance, thread: thread, myUserId: store.myUserId,
                             instanceKeyB64: store.instanceKey())
        } else {
            ProgressView().task { _ = await store.openOrCreateAppThread(app: "admin", title: "Admin") }
        }
    }
}
