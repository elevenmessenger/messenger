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
    // Sign out = full local reset, owned by RootView (final sync push, wipe,
    // fold nav/session back to first-run).
    var onSignOut: () -> Void = {}
    // "Create a new space" (the goes-to-eleven flow, owned by RootView). Shown
    // only when home offers provisioning AND the member already has a space —
    // mirroring the web's canCreateSpace() gate (and the server's 403).
    var spacesOffered = false
    var onCreate: () -> Void = {}
    // "More" starts expanded if the active space is one of the collapsed ones,
    // so you never lose sight of where you are.
    @State private var showMore = false
    @State private var showArchived = false
    @State private var confirmSignOut = false

    private var active: [SavedInstance] { app.instances.filter { !$0.isArchived } }
    private var starred: [SavedInstance] { active.filter(\.isStarred) }
    private var others: [SavedInstance] { active.filter { !$0.isStarred } }
    private var archived: [SavedInstance] { app.instances.filter(\.isArchived) }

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
                    ForEach(active) { inst in serverRow(inst) }
                        .onMove { app.move(from: $0, to: $1) }
                } else {
                    // Each group drags independently (home's independent lists);
                    // without these, starring ANYTHING killed reorder entirely.
                    ForEach(starred) { inst in serverRow(inst) }
                        .onMove { app.moveInGroup(starred: true, from: $0, to: $1) }
                    if !others.isEmpty {
                        DisclosureGroup(isExpanded: $showMore) {
                            ForEach(others) { inst in serverRow(inst) }
                                .onMove { app.moveInGroup(starred: false, from: $0, to: $1) }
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
                // Archived spaces fold at the bottom — out of the way, never
                // gone (context menu: Unarchive). Synced to home like starring.
                if !archived.isEmpty {
                    DisclosureGroup(isExpanded: $showArchived) {
                        ForEach(archived) { inst in serverRow(inst) }
                    } label: {
                        Text("Archived")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onAppear { showMore = others.contains { $0.id == activeID } }

            Divider()


            if #unavailable(iOS 18.0) {
                // The passkey ceremony (PRF) is iOS 18-only — no sign-in
                // affordances below that; the drawer is just the server list.
                EmptyView()
            } else if signIn.sessionExists {
                if spacesOffered && !app.instances.isEmpty {
                    Button(action: onCreate) {
                        Label("Create a new space", systemImage: "plus.circle")
                            .font(.body.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                // Sign out clears the DEVICE — there's no half-signed-out
                // state with a passkey; the spaces live in the account and
                // come back on the next sign-in. Hence the confirmation.
                Button {
                    confirmSignOut = true
                } label: {
                    Label("Sign out", systemImage: "person.badge.key")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .confirmationDialog(
                    "Sign out? Your spaces, messages and keys are removed from this iPhone. Sign back in to get them back.",
                    isPresented: $confirmSignOut, titleVisibility: .visible
                ) {
                    Button("Sign Out & Clear This iPhone", role: .destructive, action: onSignOut)
                }
            } else {
                Button {
                    Task { await signIn.signIn(into: app) }
                } label: {
                    HStack(spacing: 8) {
                        if signIn.phase.busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "person.badge.key")
                        }
                        Text(signIn.phase.busy ? "Signing in…" : "Sign in")
                            .font(.body.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(signIn.phase.busy)
                // Minting is deliberately NOT part of Sign in (registering
                // always creates a new anonymous account — the web dropped the
                // create-on-sign-in fallback in #323). This is the explicit act
                // for a device with servers and no Eleven passkey yet.
                if !app.instances.isEmpty {
                    Button {
                        Task { await signIn.backUp(into: app) }
                    } label: {
                        Text("New to Eleven? Save your spaces")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(signIn.phase.busy)
                }
                // EVERY terminal state renders inline — a silent reset cost us a
                // debugging round on the first device run.
                if let status = statusLine {
                    Text(status)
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

    // The sign-in row's inline status — every terminal phase says something.
    private var statusLine: String? {
        switch signIn.phase {
        case .failed(let msg): return msg
        case .emptyBackup: return "Signed in — no spaces saved yet."
        case .backedUp(let n): return "Saved \(n) space\(n == 1 ? "" : "s") to Eleven."
        case .restored(let n): return "\(n) space\(n == 1 ? "" : "s") restored."
        case .syncing: return "Syncing your spaces…"
        case .idle, .working: return nil
        }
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
            Button { app.toggleArchive(inst) } label: {
                Label(inst.isArchived ? "Unarchive" : "Archive",
                      systemImage: inst.isArchived ? "tray.and.arrow.up" : "archivebox")
            }
            Button(role: .destructive) { app.remove(inst) } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}
