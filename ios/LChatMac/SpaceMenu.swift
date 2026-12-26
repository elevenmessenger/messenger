import LChatCore
import SwiftUI

// 🤖 The "…" beside the space's name, over its chats.
struct SpaceMenu: View {
    @ObservedObject var store: ThreadStore
    let notificationsDenied: Bool
    let editProfile: () -> Void
    let newChat: () -> Void
    let notifications: () -> Void
    let invite: () -> Void
    let discover: () -> Void

    var body: some View {
        // menuStyle(.button) + plain buttonStyle: the label lays out as OUR view
        // (glyph centered in its 30pt box). The borderless-button style added its
        // own asymmetric insets.
        Menu {
            Button("Edit Profile…", action: editProfile)
            if store.isAdmin {
                Button("Admin…") { MacSettingsRoute.shared.show(.space(store.instance.id)) }
            }
            Divider()
            Button("New Chat…", action: newChat)
            Button(notificationsDenied ? "Notifications Off — Open Settings…" : "Enable Notifications…", action: notifications)
            Divider()
            Button("Invite Someone…", action: invite)
            Button("Discover Groups…", action: discover)
            Button("Refresh") { Task { await store.refresh() } }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 30, alignment: .center)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .hoverCircle()
    }
}
