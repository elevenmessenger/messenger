import LChatCore
import SwiftUI
import UIKit

// The space switcher: a menu-styled dropdown anchored under the chat list's
// top-left space button (it replaced the old slide-in ServerDrawer). The panel
// shows the favourites (starred spaces, capped at 11) plus the fixed actions —
// More (the full management sheet), Create a new space, and Sign in/out.
//
// Row gestures, disambiguated by time-then-movement:
//   tap                      → switch to that space
//   ~0.2s hold, then slide   → drag-reorder the favourites (haptic on lift)
//   full still long-press    → the row's context menu (Star/Archive/Remove)
struct SpaceSwitcherPanel: View {
    @EnvironmentObject var app: AppState
    let activeID: String?
    /// Shared with the first-run screen (owned by RootView): the panel offers
    /// "Sign in with Eleven" until a home session exists, so a device that
    /// joined by invite link can start syncing its server list any time.
    @ObservedObject var signIn: HomeSignInModel
    // "Create a new space" gate — home must offer provisioning AND the member
    // must already have a space (the web's canCreateSpace; the server 403s too).
    var spacesOffered = false
    var onSelect: (SavedInstance) -> Void
    var onMore: () -> Void
    var onCreate: () -> Void
    var onSignOut: () -> Void

    // Live reorder state: which favourite the finger holds and how far it has
    // slid. @GestureState so a system-cancelled gesture — notably the context
    // menu taking over a stationary press — snaps the lift back by itself.
    private struct DragState: Equatable {
        var id: String
        var offset: CGFloat
    }
    @GestureState private var drag: DragState?

    private let rowHeight: CGFloat = 52
    private let panelWidth: CGFloat = 300

    private var active: [SavedInstance] { app.instances.filter { !$0.isArchived } }
    private var starred: [SavedInstance] { active.filter(\.isStarred) }
    // Up to 11 favourites. With nothing starred the switcher still has to be
    // useful, so it falls back to the head of the list; anything beyond the
    // cap is reachable through More.
    private var shown: [SavedInstance] { Array((starred.isEmpty ? active : starred).prefix(11)) }

    var body: some View {
        VStack(spacing: 0) {
            favouriteRows
            Divider().padding(.vertical, 4)
            Button(action: onMore) {
                actionRow("More", systemImage: "ellipsis.circle")
            }
            .buttonStyle(.plain)
            if #available(iOS 18.0, *), signIn.sessionExists,
               spacesOffered, !app.instances.isEmpty {
                Button(action: onCreate) {
                    actionRow("Create a new space", systemImage: "plus.circle", tint: .accentColor)
                }
                .buttonStyle(.plain)
            }
            if #unavailable(iOS 18.0) {
                // The passkey ceremony (PRF) is iOS 18-only — no account
                // affordances below that; the panel is just the space list.
                EmptyView()
            } else {
                Divider().padding(.vertical, 4)
                accountSection
            }
        }
        .padding(.vertical, 8)
        .frame(width: panelWidth)
    }

    // ---- favourites (tap = switch, hold+slide = reorder) --------------------

    private var favouriteRows: some View {
        // Fixed row heights so the reorder math is pure arithmetic; the list
        // only scrolls past eight rows (the 11-favourite worst case on a small
        // phone), and stays a plain column otherwise so the drag never has to
        // fight a scroll recognizer.
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, inst in
                    favouriteRow(inst, index: index)
                }
            }
        }
        .frame(height: min(CGFloat(shown.count), 8) * rowHeight)
        .scrollDisabled(shown.count <= 8)
    }

    private func favouriteRow(_ inst: SavedInstance, index: Int) -> some View {
        let lifted = drag?.id == inst.id
        let offset = rowOffset(index)
        return Button { onSelect(inst) } label: {
            SpaceRow(instance: inst, active: inst.id == activeID,
                     photo: app.serverAvatars[inst.id])
                .padding(.horizontal, 10)
                .frame(height: rowHeight)
        }
        .buttonStyle(.plain)
        .background(inst.id == activeID ? Color(.secondarySystemFill) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 6)
        .contextMenu { SpaceMenuItems(instance: inst) }
        .offset(y: offset)
        .scaleEffect(lifted ? 1.03 : 1)
        .shadow(color: .black.opacity(lifted ? 0.15 : 0), radius: 8, y: 3)
        .zIndex(lifted ? 1 : 0)
        // Neighbours animate out of the way; the lifted row tracks the finger raw.
        .animation(lifted ? nil : .easeInOut(duration: 0.18), value: offset)
        .gesture(reorderGesture(inst))
    }

    // Where a row sits while a drag is in flight: the held row follows the
    // finger; rows between its start and its would-be slot shift one row over.
    private func rowOffset(_ index: Int) -> CGFloat {
        guard let drag, let src = shown.firstIndex(where: { $0.id == drag.id }) else { return 0 }
        if index == src { return drag.offset }
        let dst = targetIndex(src: src, offset: drag.offset)
        if src < dst, index > src, index <= dst { return -rowHeight }
        if dst < src, index >= dst, index < src { return rowHeight }
        return 0
    }

    private func targetIndex(src: Int, offset: CGFloat) -> Int {
        let moved = Int((offset / rowHeight).rounded())
        return min(max(src + moved, 0), shown.count - 1)
    }

    // The tap/drag/long-press disambiguation: a 0.2s hold gates the drag (so a
    // plain tap stays the Button's), and the lift waits for actual movement —
    // a press that stays put is en route to the context menu, whose recognizer
    // then cancels this gesture (@GestureState resets the lift on its own).
    private func reorderGesture(_ inst: SavedInstance) -> some Gesture {
        LongPressGesture(minimumDuration: 0.2)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($drag) { value, state, _ in
                guard case .second(true, let dragValue) = value else { return }
                let dy = dragValue?.translation.height ?? 0
                if state == nil {
                    guard abs(dy) > 3 else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred() // lift
                } else if let s = state, let src = shown.firstIndex(where: { $0.id == inst.id }),
                          targetIndex(src: src, offset: s.offset) != targetIndex(src: src, offset: dy) {
                    UISelectionFeedbackGenerator().selectionChanged() // slot change
                }
                state = DragState(id: inst.id, offset: dy)
            }
            .onEnded { value in
                guard case .second(true, let dragValue?) = value else { return }
                commitReorder(of: inst, by: dragValue.translation.height)
            }
    }

    private func commitReorder(of inst: SavedInstance, by dy: CGFloat) {
        guard abs(dy) > 3, let src = shown.firstIndex(where: { $0.id == inst.id }) else { return }
        let dst = targetIndex(src: src, offset: dy)
        guard dst != src else { return }
        // move(fromOffsets:toOffset:) semantics: moving down, the destination
        // names the slot in the pre-removal array, so it's one past the target.
        let to = dst > src ? dst + 1 : dst
        if starred.isEmpty {
            // The unstarred fallback list — reorder the whole list, like the
            // old drawer's flat mode.
            app.move(from: IndexSet(integer: src), to: to)
        } else {
            app.moveInGroup(starred: true, from: IndexSet(integer: src), to: to)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // ---- account (sign in / sign out) ---------------------------------------

    @ViewBuilder private var accountSection: some View {
        if signIn.sessionExists {
            // Sign out clears the DEVICE — there's no half-signed-out state
            // with a passkey; the spaces live in the account and come back on
            // the next sign-in. Hence the confirmation (owned by the presenter,
            // so it survives this popover's dismissal).
            Button(action: onSignOut) {
                actionRow("Sign out", systemImage: "person.badge.key")
            }
            .buttonStyle(.plain)
        } else {
            Button {
                Task { await signIn.signIn(into: app) }
            } label: {
                actionRow(signIn.phase.busy ? "Signing in…" : "Sign in",
                          systemImage: "person.badge.key", busy: signIn.phase.busy)
            }
            .buttonStyle(.plain)
            .disabled(signIn.phase.busy)
            // Minting is deliberately NOT part of Sign in (registering always
            // creates a new anonymous account — the web dropped the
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
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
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
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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

    // A fixed action row, its glyph centered on the avatar column above.
    private func actionRow(_ title: String, systemImage: String,
                           tint: Color? = nil, busy: Bool = false) -> some View {
        HStack(spacing: 12) {
            Group {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                        .font(.title3)
                        .foregroundStyle(tint ?? Color.primary)
                }
            }
            .frame(width: 36)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(tint ?? Color.primary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .contentShape(Rectangle())
    }
}

// The full space list — everything the dropdown elides: ALL active spaces
// (favourites first, the rest below), standard List drag-to-reorder within
// each group, and the manage context menu. Archived spaces stay hidden here
// too (they live in the account — unarchive on the home page).
struct SpaceListSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let activeID: String?
    var onSelect: (SavedInstance) -> Void

    private var active: [SavedInstance] { app.instances.filter { !$0.isArchived } }
    private var starred: [SavedInstance] { active.filter(\.isStarred) }
    private var others: [SavedInstance] { active.filter { !$0.isStarred } }

    var body: some View {
        NavigationStack {
            List {
                if starred.isEmpty {
                    Section {
                        ForEach(active) { row($0) }
                            .onMove { app.move(from: $0, to: $1) }
                    }
                } else {
                    // Each group drags independently (home's independent lists);
                    // without these, starring ANYTHING killed reorder entirely.
                    Section("Favourites") {
                        ForEach(starred) { row($0) }
                            .onMove { app.moveInGroup(starred: true, from: $0, to: $1) }
                    }
                    if !others.isEmpty {
                        Section("More") {
                            ForEach(others) { row($0) }
                                .onMove { app.moveInGroup(starred: false, from: $0, to: $1) }
                        }
                    }
                }
            }
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func row(_ inst: SavedInstance) -> some View {
        Button { onSelect(inst) } label: {
            SpaceRow(instance: inst, active: inst.id == activeID,
                     photo: app.serverAvatars[inst.id])
        }
        .foregroundStyle(.primary)
        .contextMenu { SpaceMenuItems(instance: inst) }
    }
}

// One space: avatar, name, host subtitle, checkmark on the active one —
// shared by the dropdown's favourites and the More sheet.
private struct SpaceRow: View {
    let instance: SavedInstance
    let active: Bool
    var photo: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: instance.displayName, size: 36, photo: photo)
            VStack(alignment: .leading, spacing: 2) {
                Text(instance.displayName).font(.headline).lineLimit(1)
                // The host, unless the title already IS the host (no group
                // name yet) — no point showing it twice.
                if instance.displayName != instance.hostLabel {
                    Text(instance.hostLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if active {
                Image(systemName: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

// The manage menu shared by the dropdown rows and the More sheet rows.
private struct SpaceMenuItems: View {
    @EnvironmentObject var app: AppState
    let instance: SavedInstance

    var body: some View {
        Button { app.toggleStar(instance) } label: {
            Label(instance.isStarred ? "Unstar" : "Star",
                  systemImage: instance.isStarred ? "star.slash" : "star")
        }
        Button { app.toggleArchive(instance) } label: {
            Label(instance.isArchived ? "Unarchive" : "Archive",
                  systemImage: instance.isArchived ? "tray.and.arrow.up" : "archivebox")
        }
        Button(role: .destructive) { app.remove(instance) } label: {
            Label("Remove", systemImage: "trash")
        }
    }
}
