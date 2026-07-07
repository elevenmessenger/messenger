import LChatCore
import SwiftUI

// The server switcher: the Mac app's rail, as a slide-in drawer. Every saved
// server, the active one ticked, plus the same "Add a chat" flow as the Mac.
// Presented by RootView as a leading overlay; tapping the dimmed area dismisses.
struct ServerDrawer: View {
    @EnvironmentObject var app: AppState
    @AppStorage("nativeFeedIOS") private var nativeFeedIOS = false
    @AppStorage("legacyFeedIOS") private var legacyFeedIOS = false
    let activeID: String?
    var onSelect: (SavedInstance) -> Void
    var onAdd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Servers")
                .font(.title2.weight(.semibold))
                .accessibilityIdentifier("server-drawer-title") // disambiguates from the toolbar button's label in UI tests
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 10)

            // A List (not a ScrollView) so rows can be reordered: .onMove gives the
            // standard long-press-and-drag, and the new order persists via AppState.
            List {
                ForEach(app.instances) { inst in
                    row(inst)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 10))
                }
                .onMove { app.move(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider()

            Button(action: onAdd) {
                Label("Add a chat", systemImage: "plus")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // iOS adoption of the native feed — opt-in until it reaches parity
            // with the webview chat (docs/native-chat.md).
            Toggle(isOn: $nativeFeedIOS) {
                Label("Native chat (beta)", systemImage: "sparkles")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, nativeFeedIOS ? 4 : 14)
            // A/B while the two feed engines are compared: SwiftUI (the
            // pre-UIKit implementation) vs the UICollectionView container.
            if nativeFeedIOS {
                Toggle(isOn: $legacyFeedIOS) {
                    Label("SwiftUI feed engine", systemImage: "testtube.2")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
            }
        }
        .frame(width: 300)
        .frame(maxHeight: .infinity)
        // The panel paints to the screen edge, but the content (the Add row) stays
        // inside the safe area so it clears the home indicator.
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private func row(_ inst: SavedInstance) -> some View {
        Button { onSelect(inst) } label: {
            HStack(spacing: 12) {
                Avatar(name: inst.displayName, size: 36, photo: app.serverAvatars[inst.id])
                VStack(alignment: .leading, spacing: 2) {
                    Text(inst.displayName).font(.headline).lineLimit(1)
                    // The host, unless the title already IS the host (no group
                    // name yet) — no point showing it twice.
                    if inst.displayName != inst.hostLabel {
                        Text(inst.hostLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if inst.id == activeID {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(inst.id == activeID ? Color(.secondarySystemFill) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            Button(role: .destructive) { app.remove(inst) } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}
