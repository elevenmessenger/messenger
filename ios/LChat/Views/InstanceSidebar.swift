import LChatCore
import SwiftUI

// The server switcher: the Mac app's rail, as a slide-in drawer. Every saved
// server, the active one ticked, plus the same "Add a chat" flow as the Mac.
// Presented by RootView as a leading overlay; tapping the dimmed area dismisses.
struct ServerDrawer: View {
    @EnvironmentObject var app: AppState
    let activeID: String?
    /// Shared with the first-run screen (owned by RootView): the drawer offers
    /// "Sign in with Eleven" until a home session exists, so a device that
    /// joined by invite link can start syncing its server list any time.
    @ObservedObject var signIn: HomeSignInModel
    var onSelect: (SavedInstance) -> Void
    var onAdd: () -> Void
    // "More" starts expanded if the active space is one of the collapsed ones,
    // so you never lose sight of where you are.
    @State private var showMore = false
    @State private var homeSignedIn = HomeSessionStore.load() != nil

    private var starred: [SavedInstance] { app.instances.filter(\.isStarred) }
    private var others: [SavedInstance] { app.instances.filter { !$0.isStarred } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Servers")
                .font(.title2.weight(.semibold))
                .accessibilityIdentifier("server-drawer-title") // disambiguates from the toolbar button's label in UI tests
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 10)

            // Once anything is starred, the rail shows only the stars and folds
            // the rest under "More" (matching the home page); with nothing starred
            // it's the flat, drag-reorderable list.
            List {
                if starred.isEmpty {
                    ForEach(app.instances) { inst in serverRow(inst) }
                        .onMove { app.move(from: $0, to: $1) }
                } else {
                    ForEach(starred) { inst in serverRow(inst) }
                    if !others.isEmpty {
                        DisclosureGroup(isExpanded: $showMore) {
                            ForEach(others) { inst in serverRow(inst) }
                        } label: {
                            Text("More")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onAppear { showMore = others.contains { $0.id == activeID } }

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

            if !homeSignedIn {
                Button {
                    Task {
                        await signIn.signIn(into: app)
                        homeSignedIn = HomeSessionStore.load() != nil
                    }
                } label: {
                    HStack(spacing: 8) {
                        if signIn.phase == .working {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "person.badge.key")
                        }
                        Text(signIn.phase == .working ? "Signing in…" : "Sign in with Eleven")
                            .font(.body.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(signIn.phase == .working)
                // Ceremony/restore failures render inline under the row —
                // success needs no banner (the restored servers just appear).
                if case .failed(let msg) = signIn.phase {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                }
            }
        }
        .frame(width: 300)
        .frame(maxHeight: .infinity)
        // The panel paints to the screen edge, but the content (the Add row) stays
        // inside the safe area so it clears the home indicator.
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    // A server row plus the common list-row chrome (used in every section).
    private func serverRow(_ inst: SavedInstance) -> some View {
        row(inst)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 10))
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
                if inst.isStarred {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .accessibilityLabel("Starred")
                }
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
            Button { app.toggleStar(inst) } label: {
                Label(inst.isStarred ? "Unstar" : "Star",
                      systemImage: inst.isStarred ? "star.slash" : "star")
            }
            Button(role: .destructive) { app.remove(inst) } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}
