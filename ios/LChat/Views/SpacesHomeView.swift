import LChatCore
import SwiftUI

// 🤖 The app's root screen: your spaces (the Mimestream shape — the account
// screen sits BEHIND the mailbox you live in). Day to day you're in a space's
// chat list, pushed on top of this; "back" brings you here to switch. Starred
// spaces lead, the rest follow in the order you know them (capped, with More…
// opening the full management sheet), creating a space is the bottom-right +,
// and your own avatar (top-left) holds the account acts — Edit profile, Sign
// in/out. Archived spaces stay hidden here, exactly as in the old switcher.
struct SpacesHomeView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var nav: NavModel
    /// Shared with the first-run screen (owned by RootView): a device that has
    /// spaces but no Eleven session yet can sign in / back up from here.
    @ObservedObject var signIn: HomeSignInModel
    // "Create a new space" gate — home must offer provisioning AND the member
    // must already have a space (the web's canCreateSpace; the server 403s too).
    var spacesOffered = false
    var onSelect: (SavedInstance) -> Void
    var onSignOut: () -> Void
    var onCreate: () -> Void

    @State private var showAllSpaces = false
    @State private var showProfile = false

    private var active: [SavedInstance] { app.instances.filter { !$0.isArchived } }
    private var starred: [SavedInstance] { active.filter(\.isStarred) }
    private var others: [SavedInstance] { active.filter { !$0.isStarred } }
    // Beyond the cap the list stops being a launcher — More… opens the full
    // sheet (same number the old dropdown used for its favourites).
    private let othersCap = 11

    // The space whose hat you're currently wearing — the selected one, else
    // the first you'd land in. Names the avatar + scopes Edit profile.
    private var current: SavedInstance? {
        app.instances.first { $0.id == nav.instanceID } ?? active.first ?? app.instances.first
    }

    var body: some View {
        List {
            if !starred.isEmpty {
                Section("Starred") {
                    ForEach(starred) { row($0) }
                        .onMove { app.moveInGroup(starred: true, from: $0, to: $1) }
                }
            }
            if !others.isEmpty {
                // Named only when Starred is up — alone, the title says it.
                Section(starred.isEmpty ? "" : "Spaces") {
                    ForEach(others.prefix(othersCap)) { row($0) }
                        .onMove { app.moveInGroup(starred: false, from: $0, to: $1) }
                    if others.count > othersCap {
                        Button { showAllSpaces = true } label: {
                            Label("More…", systemImage: "ellipsis.circle")
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            // EVERY terminal sign-in state renders inline — a silent reset
            // cost us a debugging round on the first device run.
            if let status = statusLine {
                Section { } footer: {
                    Text(status).frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .navigationTitle("Spaces")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { accountMenu }
        }
        // Create a new space: the idiomatic bottom-right +.
        .overlay(alignment: .bottomTrailing) {
            if createOffered {
                Button(action: onCreate) {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.accentColor))
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                }
                .padding(20)
                .accessibilityLabel("Create a new space")
            }
        }
        // The full space list (management lives there).
        .sheet(isPresented: $showAllSpaces) {
            SpaceListSheet(activeID: nav.instanceID) { inst in
                showAllSpaces = false
                onSelect(inst)
            }
        }
        // Edit profile — today this is the CURRENT space's profile (display
        // name, presence, theme). One shared profile across spaces: issue #576.
        .sheet(isPresented: $showProfile) {
            if let store = nav.store {
                ServerSettingsSheet(store: store)
            }
        }
    }

    private func row(_ inst: SavedInstance) -> some View {
        Button { onSelect(inst) } label: {
            SpaceRow(instance: inst, active: inst.id == nav.instanceID,
                     photo: app.serverAvatars[inst.id])
        }
        .foregroundStyle(.primary)
        .contextMenu { SpaceMenuItems(instance: inst) }
    }

    // ---- account (avatar → Edit profile / Sign in / Sign out) ---------------

    private var accountMenu: some View {
        Menu {
            Button { showProfile = true } label: {
                Label("Edit profile", systemImage: "person.crop.circle")
            }
            .disabled(nav.store == nil)
            if #unavailable(iOS 18.0) {
                // The passkey ceremony (PRF) is iOS 18-only — no account
                // affordances below that.
                EmptyView()
            } else if signIn.sessionExists {
                Button(role: .destructive, action: onSignOut) {
                    Label("Sign out", systemImage: "person.badge.key")
                }
            } else {
                Button {
                    Task { await signIn.signIn(into: app) }
                } label: {
                    Label(signIn.phase.busy ? "Signing in…" : "Sign in",
                          systemImage: "person.badge.key")
                }
                .disabled(signIn.phase.busy)
                // Registering always creates a new anonymous account (the web
                // dropped create-on-sign-in in #323) — this is the explicit
                // act for a device with spaces and no Eleven passkey yet.
                if !app.instances.isEmpty {
                    Button {
                        Task { await signIn.backUp(into: app) }
                    } label: {
                        Label("Save your spaces to Eleven", systemImage: "arrow.up.doc")
                    }
                    .disabled(signIn.phase.busy)
                }
            }
        } label: {
            Avatar(name: current?.screenName ?? "?", size: 30, source: myAvatarSource)
        }
        .accessibilityLabel("Account")
    }

    // My profile photo in the current space — the store must have loaded its
    // roster (it has, whenever you've been in the space this launch); until
    // then the initials stand in, exactly like every other avatar.
    private var myAvatarSource: AvatarSource? {
        guard let store = nav.store,
              let me = store.roster.first(where: { $0.user_id == store.myUserId })
        else { return nil }
        return store.avatarSource(for: me)
    }

    private var createOffered: Bool {
        if #available(iOS 18.0, *) {
            return signIn.sessionExists && spacesOffered && !app.instances.isEmpty
        }
        return false
    }

    // The sign-in acts' inline status — every terminal phase says something.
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
}
