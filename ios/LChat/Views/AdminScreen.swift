import LChatCore
import SwiftUI

// 🤖 One page of a space's Admin on the iPhone, pushed like any other screen. The
// pages themselves are shared with the Mac (LChatCore AdminPages).
struct AdminScreen: View {
    @ObservedObject var store: ThreadStore
    let place: AdminPlace
    @Binding var path: [Route]
    @EnvironmentObject private var app: AppState
    @State private var inviting = false

    var body: some View {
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
