import LChatCore
import SwiftUI

// 🤖 The app's root screen: your spaces (the Mimestream shape — the account
// screen sits BEHIND the mailbox you live in). Day to day you're in a space's
// chat list, pushed on top of this; "back" brings you here to switch. The
// space you live in leads under "Current", starred spaces follow, then the
// rest in the order you know them (capped, with More… opening the full
// management sheet). Creating a space is the top-right +, and your own avatar
// (top-left) holds the account acts — Edit profile, Sign in/out. Archived
// spaces stay hidden here, exactly as in the old switcher.
struct SpacesHomeView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var nav: NavModel
    /// Shared with the first-run screen (owned by RootView): a device that has
    /// spaces but no Eleven session yet can sign in / back up from here.
    @ObservedObject var signIn: HomeSignInModel
    /// 🤖 Approve from a device you already use — this device's inbox of
    /// requests (RootView polls it while the app is in the foreground and
    /// unlocked). Shown inline at the top of the list while one is open, and
    /// from the account menu.
    @ObservedObject var inbox: ApprovalInbox
    /// The space you actually live in (stamped by opening one) — nil on a
    /// device that doesn't know yet (fresh sign-in). Distinct from
    /// nav.instanceID, which may be a context-only selection.
    var currentID: String?
    // "Create a new space" gate — home must offer provisioning AND the member
    // must already have a space (the web's canCreateSpace; the server 403s too).
    var spacesOffered = false
    var onSelect: (SavedInstance) -> Void
    var onSignOut: () -> Void
    var onCreate: () -> Void

    @State private var showAllSpaces = false
    @State private var showProfile = false
    @State private var showUnlock = false
    @State private var showApprove = false
    @State private var showDevices = false
    // 🤖 + ▸ Add from a link: the paste sheet, and the link it picked —
    // handed to the confirm card only once this sheet has gone (two sheets
    // can't stack from one screen).
    @State private var showAddFromLink = false
    @State private var pickedLink: String?
    // 🤖 Whether this device's spaces reached the Eleven account.
    @ObservedObject private var save = HomeSaveStatus.shared
    // The More group's disclosure, remembered across launches (Mimestream's
    // collapsible Favorites).
    @AppStorage("homeMoreExpanded") private var moreExpanded = true

    private var active: [SavedInstance] { app.instances.filter { !$0.isArchived } }
    // "Current" is a SHORTCUT — the space also keeps its ordinary slot in
    // Starred/More, so nothing reshuffles when the current space changes.
    private var starred: [SavedInstance] { active.filter(\.isStarred) }
    private var others: [SavedInstance] { active.filter { !$0.isStarred } }
    // Beyond the cap the list stops being a launcher — the full sheet has the rest.
    private let othersCap = 11

    // The space whose hat you're currently wearing — the selected one, else
    // the first you'd land in. Names the avatar + scopes Edit profile.
    private var current: SavedInstance? {
        app.instances.first { $0.id == nav.instanceID } ?? active.first ?? app.instances.first
    }

    var body: some View {
        List {
            // 🤖 Removed in "Your devices" elsewhere: signed out of Eleven,
            // spaces kept — say so plainly, inline, until the next sign-in.
            if signIn.removedNotice && !signIn.sessionExists {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(HomeRemoval.notice())
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Got it") { HomeRemoval.clearNotice() }
                            .font(.callout.weight(.semibold))
                    }
                    .padding(.vertical, 4)
                }
            }
            // 🤖 A save to the account that didn't land — a standing line
            // (never a toast) until a later save does.
            if signIn.sessionExists, save.state.isBehind {
                Section { saveLine }
            }
            // A device asking to open your spaces — inline, above everything,
            // only while a request is open (never a floating toast).
            if inbox.hasRequest {
                Section {
                    ApprovalInboxCard(inbox: inbox, primaryStyle: ApprovalPrimaryButtonStyle())
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .listRowBackground(Color.clear)
                }
            }
            if let cur = app.instances.first(where: { $0.id == currentID }) {
                Section("Current") { row(cur) }
            }
            if !starred.isEmpty {
                Section("Starred") {
                    ForEach(starred) { row($0) }
                        .onMove { app.moveInGroup(starred: true, from: $0, to: $1) }
                }
            }
            if !others.isEmpty {
                Section {
                    if moreExpanded || untitled { moreRows }
                } header: {
                    // With nothing above it, a "More" header has no referent —
                    // the rows just ARE the list, always shown.
                    if !untitled { moreHeader }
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
            // Create a new space / add one from a link — a quiet, secondary
            // act: a plain toolbar glyph, not a floating prominent button.
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if createOffered {
                        Button(action: onCreate) {
                            Label("Create a new space", systemImage: "sparkles")
                        }
                    }
                    Button { showAddFromLink = true } label: {
                        Label(AddFromLinkCopy.addFromLinkTitle, systemImage: "link.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add a space")
            }
        }
        .sheet(isPresented: $showAddFromLink, onDismiss: {
            if let link = pickedLink {
                pickedLink = nil
                app.offerInvite(link)
            }
        }) {
            AddFromLinkPasteSheet { pickedLink = $0 }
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
        .sheet(isPresented: $showUnlock) { UnlockSpacesSheet(model: signIn) }
        .sheet(isPresented: $showApprove) { ApproveDeviceSheet(inbox: inbox) }
        .sheet(isPresented: $showDevices) {
            WaysToUnlockSheet(doors: signIn.phraseDoors) {
                showDevices = false
                onSignOut()
            }
        }
    }

    private func row(_ inst: SavedInstance) -> some View {
        Button { onSelect(inst) } label: {
            SpaceRow(instance: inst, active: false,
                     photo: app.serverAvatars[inst.id], chevron: true,
                     detail: app.instances.twinDetails[inst.id] ?? "")
        }
        .foregroundStyle(.primary)
        .contextMenu { SpaceMenuItems(instance: inst) }
    }

    // ---- the More group (collapsible) ----------------------------------------

    // No Current or Starred group above → "More" would have no referent.
    private var untitled: Bool { currentID == nil && starred.isEmpty }

    @ViewBuilder private var moreRows: some View {
        ForEach(others.prefix(othersCap)) { row($0) }
            .onMove { app.moveInGroup(starred: false, from: $0, to: $1) }
        if others.count > othersCap {
            Button { showAllSpaces = true } label: {
                Label("All spaces…", systemImage: "ellipsis.circle")
            }
            .foregroundStyle(.primary)
        }
    }

    private var moreHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { moreExpanded.toggle() }
        } label: {
            HStack {
                Text("More")
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(moreExpanded ? 0 : -90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More spaces")
        .accessibilityValue(moreExpanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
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
                // 🤖 Signed in through Apple/email/etc. against an account
                // whose saved spaces are still locked — reachable now that an
                // invite can be joined straight after such a sign-in (the
                // add-from-link sheet). The unlock restores the saved spaces
                // and pushes the ones joined here up to the account.
                // 🤖 …which now opens the sealed landing in a sheet: approve
                // from a device you already use, or the passkey.
                if signIn.sessionSealed {
                    Button {
                        showUnlock = true
                    } label: {
                        Label(signIn.phase.busy ? "Unlocking…" : "Unlock your spaces",
                              systemImage: "lock.open")
                    }
                    .disabled(signIn.phase.busy)
                } else {
                    // 🤖 Approve a new device (badged on the avatar while a
                    // request is open).
                    Button {
                        showApprove = true
                    } label: {
                        Label("Approve a new device",
                              systemImage: inbox.hasRequest ? "lock.shield.fill" : "lock.shield")
                    }
                    // 🤖 Ways to unlock (was "Your devices") — every device,
                    // password-manager key and phrase that opens the saved
                    // spaces; device Remove sticks (signed out, approve again).
                    Button {
                        showDevices = true
                    } label: {
                        Label(PhraseCopy.t("manage.menu"), systemImage: "key")
                    }
                }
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
                // A device asking to open your spaces: a quiet badge, never a
                // pop-up — the inline card above the list carries the ask.
                .overlay(alignment: .topTrailing) {
                    if inbox.hasRequest {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .accessibilityLabel("Account")
        .accessibilityValue(inbox.hasRequest ? "A device is asking to open your spaces" : "")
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

    // 🤖 The save line: what didn't reach the account, and the one act that
    // fixes it — Retry, or Unlock when the saved list is locked here.
    @ViewBuilder private var saveLine: some View {
        let locked = save.state == .needsUnlock && signIn.sessionSealed
        VStack(alignment: .leading, spacing: 8) {
            // Colour on the icon only; the words stay primary (contrast).
            Label {
                Text(locked ? HomeSaveCopy.needsUnlock : HomeSaveCopy.notSaved)
                    .foregroundStyle(.primary)
            } icon: {
                Image(systemName: locked ? "lock.fill" : "exclamationmark.icloud.fill")
                    .foregroundStyle(locked ? Color.accentColor : .red)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            if locked {
                Button(HomeSaveCopy.unlock) { showUnlock = true }
                    .font(.callout.weight(.semibold))
                    .disabled(signIn.phase.busy)
            } else {
                Button(HomeSaveCopy.retry) { HomeSync.pushSoon(instances: app.instances) }
                    .font(.callout.weight(.semibold))
                    .accessibilityLabel(HomeSaveCopy.retryLabel)
            }
        }
        .padding(.vertical, 4)
    }

    // The sign-in acts' inline status — every terminal phase says something.
    private var statusLine: String? {
        switch signIn.phase {
        case .failed(let msg): return msg
        // 🤖 This screen only shows with spaces on the device, so "no spaces
        // saved yet" (the account's answer at sign-in) read as wrong the
        // moment a joined space sat right above it. Say what's happening —
        // the push carrying them up — or nothing; a push that fails gets the
        // standing save line instead.
        case .emptyBackup: return save.state == .saving ? HomeSaveCopy.saving : nil
        case .backedUp(let n): return "Saved \(n) space\(n == 1 ? "" : "s") to Eleven."
        case .restored(let n): return "\(n) space\(n == 1 ? "" : "s") restored."
        case .sealed: return "Signed in — unlock your spaces from a device you already use."
        case .syncing: return "Syncing your spaces…"
        case .idle, .working: return nil
        }
    }
}
