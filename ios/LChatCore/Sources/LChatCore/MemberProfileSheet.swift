import SwiftUI

// A member's profile card — the native twin of the web's viewProfile
// (shell.js): photo, the name I show for them, their published name when I
// call them something else, the keep/adopt choice after they rename, and
// "Call them something else" (#577). Shared by iOS and Mac; each app presents
// it as a sheet/popover from a member row or a DM header.
public struct MemberProfileSheet<AvatarView: View>: View {
    @ObservedObject var store: ThreadStore
    let uid: String
    // Message them (the web card's action): the presenter supplies the
    // navigation to a thread id — nil when the card was reached from THEIR
    // DM (where the button is noise) or from a surface that can't hop.
    private let onOpenThread: ((String) -> Void)?
    // The avatar slot: each app supplies its own avatar view (they live at the
    // app layer, not in LChatCore).
    private let avatar: (RosterEntry) -> AvatarView
    @Environment(\.dismiss) private var dismiss

    @State private var editing = false
    @State private var draft = ""
    @State private var syncing = false
    @State private var showReport = false
    @State private var msgBusy = false
    @State private var msgNote: String?
    @State private var blockBusy = false
    @State private var blockFailed = false
    @State private var removeBusy = false
    @State private var removeProblem: String?
    @State private var confirmRemove = false
    @State private var confirmBan = false
    @State private var pays = false
    @FocusState private var draftFocused: Bool

    public init(store: ThreadStore, uid: String,
                onOpenThread: ((String) -> Void)? = nil,
                @ViewBuilder avatar: @escaping (RosterEntry) -> AvatarView) {
        self.store = store
        self.uid = uid
        self.onOpenThread = onOpenThread
        self.avatar = avatar
    }

    private var entry: RosterEntry? { store.roster.first { $0.user_id == uid } }
    private var shownName: String { store.displayName(for: uid) }
    private var publishedName: String { entry?.label ?? "" }
    private var isPerson: Bool { !(entry?.isAgent ?? false) && uid != store.myUserId }

    public var body: some View {
        #if os(iOS)
        // 🤖 Half a screen tall, so a bigger text size or an admin's two extra
        // buttons run past the end of it.
        ScrollView { card.frame(maxWidth: .infinity) }
            .scrollBounceBehavior(.basedOnSize)
            .overlay(alignment: .topTrailing) { done.padding(.trailing, 14).padding(.top, 4) } // clear of the corner
            .presentationDetents([.medium, .large])
        #else
        card.overlay(alignment: .topTrailing) { done }
        #endif
    }

    private var card: some View {
        VStack(spacing: 10) {
            if let entry {
                avatar(entry)
            }
            HStack(spacing: 6) {
                Text(shownName.isEmpty ? "Someone" : shownName)
                    .font(.title2.weight(.semibold))
                if let entry, entry.isAgent { AgentBadge(entry.isAI ? "AI" : "BOT") }
            }

            if let about = entry?.about, !about.isEmpty {
                Text(about)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if isPerson {
                if editing {
                    editor
                } else {
                    nickArea
                }
            }

            // Message them — the web card's action when it was reached from
            // somewhere other than their DM (the member sheet, a tapped
            // @mention); on someone you've blocked it's a contradiction
            // (Unblock is below). Anyone else, bots included. Their DM door
            // may be closed (#578) — say so in place, never a silent failure.
            if let onOpenThread, uid != store.myUserId, !store.blockedPeople.contains(uid) {
                if let note = msgNote {
                    // Inline, occupying layout space — never a floating toast.
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                } else {
                    Button("Message \(shownName.isEmpty ? "them" : shownName)") {
                        msgBusy = true
                        Task {
                            if let id = await store.openOrCreateDM(uid: uid) {
                                dismiss()
                                onOpenThread(id)
                            } else {
                                // The store's own copy — "They're not
                                // accepting messages" on a closed DM door.
                                msgBusy = false
                                msgNote = store.loadError ?? "Couldn't start the chat. Try again."
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(msgBusy)
                    .padding(.top, 4)
                }
            }

            // Mute them (#578) — their messages in shared chats fold to a
            // quiet stub and never notify. Private: they don't find out, and
            // the server can't read the muted set either. Anyone but yourself
            // (bots included), matching the web's profile card.
            if uid != store.myUserId {
                Button(store.mutedPeople.contains(uid)
                    ? "Unmute \(shownName.isEmpty ? "them" : shownName)"
                    : "Mute \(shownName.isEmpty ? "them" : shownName)") {
                    let on = !store.mutedPeople.contains(uid)
                    Task { await store.setPersonMuted(uid: uid, muted: on) }
                }
                .buttonStyle(.borderless)
            }

            // Report them (#578) — the same sheet a message's Report action
            // opens, minus the quoted message. People only (the web's
            // !e.is_agent gate); a bot has no behaviour to adjudicate.
            if isPerson {
                Button("Report \(shownName.isEmpty ? "them" : shownName)") {
                    showReport = true
                }
                .buttonStyle(.borderless)
            }

            // Block them (#578): mute + end the DM + server-enforced no new
            // contact — no new DMs, no adding each other to groups. They're
            // never told. People only, like the web's profile card; the
            // footnote says plainly what each direction does.
            if isPerson {
                let blocked = store.blockedPeople.contains(uid)
                Button(blocked ? "Unblock \(shownName.isEmpty ? "them" : shownName)"
                               : "Block \(shownName.isEmpty ? "them" : shownName)",
                       role: blocked ? nil : .destructive) {
                    blockFailed = false
                    blockBusy = true
                    Task {
                        let ok = await store.setPersonBlocked(uid: uid, on: !blocked)
                        blockBusy = false
                        blockFailed = !ok
                    }
                }
                .buttonStyle(.borderless)
                .disabled(blockBusy)
                if blockFailed {
                    // Inline, occupying layout space — never a floating toast.
                    Text("Couldn't save — try again.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else {
                    Text(blocked
                        ? "Unblocking makes contact possible again — nothing reopens by itself."
                        : "Blocking mutes them, ends your direct messages, and stops new contact both ways. They won't be told.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 280)
                }
            }

            // 🤖 Removing them from the space, in the words of Admin's People
            // page (issue #578: an admin shouldn't need a report on file to act
            // on an unwanted account). People only, like the web's card; the
            // server asks again who's an admin.
            if isPerson && store.isAdmin {
                VStack(spacing: 12) {
                    removeButton(AdminWords.remove, AdminWords.removeSub) { confirmRemove = true }
                    removeButton(AdminWords.ban, AdminWords.banSub) { confirmBan = true }
                    if let removeProblem {
                        // Inline, occupying layout space — never a floating toast.
                        Text(removeProblem).font(.footnote).foregroundStyle(.red)
                    }
                }
                .padding(.top, 6)
                .task { pays = await store.membershipTiers().contains { $0.paid(by: uid) } }
            }
        }
        .sheet(isPresented: $showReport) {
            ReportSheet(store: store, uid: uid)
        }
        .alert(askRemove.heading, isPresented: $confirmRemove) {
            Button(askRemove.yes, role: .destructive) { removeThem(ban: false) }
            Button(askRemove.no, role: .cancel) {}
        } message: { Text(askRemove.detail) }
        .alert(askBan.heading, isPresented: $confirmBan) {
            Button(askBan.yes, role: .destructive) { removeThem(ban: true) }
            Button(askBan.no, role: .cancel) {}
        } message: { Text(askBan.detail) }
        .padding(24)
        .padding(.top, 8) // room for the Done control above the avatar
        .frame(minWidth: 280)
    }

    // A sheet needs an explicit way out — macOS has no swipe-down and no
    // click-outside, and Esc only works when a button claims cancelAction.
    // While the rename editor is up, ITS Cancel owns Esc (cancel the edit,
    // not the card), so Done yields the shortcut.
    private var done: some View {
        Button("Done") { dismiss() }
            .buttonStyle(.borderless)
            .keyboardShortcut(editing ? nil : .cancelAction)
            .padding(10)
            .accessibilityLabel("Close profile")
    }

    // The per-viewer names block: the pending keep/adopt choice, the
    // "Goes by" line, and the rename entry point.
    @ViewBuilder private var nickArea: some View {
        if let notice = store.renameNotice(for: uid) {
            VStack(spacing: 8) {
                (Text(notice.from).bold() + Text(" now goes by ") + Text(notice.to).bold())
                    .font(.subheadline)
                HStack(spacing: 10) {
                    Button("Use \(notice.to)") { resolve(keep: false) }
                    Button("Keep \(notice.from)") { resolve(keep: true) }
                }
                .buttonStyle(.bordered)
            }
        } else if let nick = store.nicknames[uid], !nick.name.isEmpty,
                  !publishedName.isEmpty, publishedName != nick.name {
            Text("Goes by \(publishedName)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        Button("Change the name you see") {
            draft = shownName
            editing = true
            draftFocused = true
        }
        .buttonStyle(.borderless)

        if syncing {
            Text("Couldn't reach the server just now — saved here, still syncing.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var editor: some View {
        TextField(publishedName, text: $draft)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 240)
            .focused($draftFocused)
            .accessibilityLabel("Your name for them")
            .onSubmit { save() }
        HStack(spacing: 10) {
            Button("Save") { save() }
                .buttonStyle(.borderedProminent)
            Button("Cancel") { editing = false }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction) // Esc cancels the edit, not the card
        }
    }

    private func save() {
        let v = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = false
        Task {
            // Typing their published name back = no override to keep.
            let ok = await store.setNickname(uid: uid, name: v == publishedName ? "" : v)
            syncing = !ok
        }
    }

    private func resolve(keep: Bool) {
        Task {
            let ok = await store.resolveRename(uid: uid, keep: keep)
            syncing = !ok
        }
    }

    private var askRemove: AdminWords.Question { AdminWords.askRemove(shownName.isEmpty ? "them" : shownName, pays: pays) }
    private var askBan: AdminWords.Question { AdminWords.askBan(shownName.isEmpty ? "them" : shownName, pays: pays) }

    private func removeButton(_ title: String, _ sub: String, _ run: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: run) {
            VStack(spacing: 2) {
                Text(title).foregroundStyle(ReadableColor.danger)
                Text(sub).font(.footnote).foregroundStyle(ReadableColor.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.borderless)
        .disabled(removeBusy)
    }

    private func removeThem(ban: Bool) {
        removeProblem = nil
        removeBusy = true
        Task {
            let ok = await store.removeFromSpace(uid: uid, ban: ban)
            removeBusy = false
            if ok { return dismiss() } // they're gone; the card has nothing to show
            let problem = ban ? AdminWords.banFailed : AdminWords.removeFailed
            removeProblem = problem
            AccessibilityNotification.Announcement(problem).post()
        }
    }
}
