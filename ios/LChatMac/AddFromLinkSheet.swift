import LChatCore
import SwiftUI

// 🤖 Spaces ▸ Add from Link…: paste any Eleven invite link and the space joins
// this Mac NATIVELY — SpaceClaim handles all three link shapes (member/setup
// invites, DM invites, add-device links) with no webview; the secret in the
// #fragment never reaches any server. addInstance persists the identity in
// the Keychain, selects the space, and pushes it to the member's Eleven
// account (home vault), so it follows them to every signed-in device.
//
// Signing in is the default path (Paul, 2026-09-24) — the iOS
// AddFromLinkConfirm's twin. Signed out, the sheet leads with the sign-in
// doors (the SAME MacSignInDoors the first-run pane runs, one door at a
// time); the moment a sign-in lands, the join proceeds on its own. Joining
// anonymously is the deliberate "…" choice and passes through an in-between
// warning first: without an account the space lives on this Mac alone. The
// copy (AddFromLinkCopy, shared with iOS) never claims a sync that won't
// happen. An arrived link (browser handoff or universal link) pre-fills the
// field; this sheet is always the confirming click — nothing joins silently.
struct AddFromLinkSheet: View {
    @EnvironmentObject var app: MacAppState
    /// RootView's first-run model — the one every Mac sign-in surface shares,
    /// so a sign-in landing here is the sign-in the rail and Settings see.
    @ObservedObject var signIn: MacHomeSignIn
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var busy = false
    @State private var error: String?
    @State private var hint: String?
    // 🤖 The invite that arrived from outside (and was parked in the
    // Keychain) — forgotten on a join or an explicit Cancel, kept otherwise.
    @State private var arrivedLink: String?

    // 🤖 `.ask`: an open join link (`/ask#l=…`) asks to join instead of
    // claiming (MacAskToJoinStep).
    private enum Step: Equatable { case confirm, signIn, withoutSigningIn, ask(AskLink) }
    @State private var step: Step = .confirm
    // Set by the warning step's "Continue without signing in": the confirm
    // step's copy then says what's true (this Mac only).
    @State private var chosenAnonymous = false
    // 🤖 The pasted invite's space by its own name + photo (its public
    // branding, read from the destination — not the link), never its address.
    @StateObject private var preview = InviteSpacePreview()

    /// The browser handoff's pre-fill (onOpenURL / the universal link stash
    /// the validated link; see LChatMacApp): consumed once, so a later manual
    /// open starts blank. The locked pane's rungs stash contextual guidance
    /// the same way.
    private func consumePendingLink() {
        if let pending = app.pendingAddLink {
            link = pending
            arrivedLink = pending
            app.pendingAddLink = nil
        }
        if let h = app.addFromLinkHint {
            hint = h
            app.addFromLinkHint = nil
        }
    }

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var linkValid: Bool { linkOrigin(trimmed) != nil }
    private var origin: String? { linkOrigin(trimmed) }
    private var spaceName: String { linkValid ? preview.name : "" }
    /// The identity this Mac already holds for the link's space, if any —
    /// then the sheet opens it as you and never claims (flow 4, review P0-6).
    private var existing: SavedInstance? {
        linkValid ? savedInstance(forInviteLink: trimmed, in: app.instances) : nil
    }
    private var accountState: AddLinkAccountState {
        AddLinkAccountState(sessionExists: signIn.sessionExists, sessionSealed: signIn.sessionSealed)
    }

    var body: some View {
        Group {
            switch step {
            case .confirm: confirmStep
            case .signIn: signInStep
            case .withoutSigningIn: withoutSigningInStep
            case .ask(let ask):
                MacAskToJoinStep(link: ask, spaceName: spaceName, suggestedName: carriedName,
                                 onJoined: joined, onClose: cancel)
                    .id(ask.linkID)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            consumePendingLink()
            // Another surface may have signed in or out since the model was
            // made; the step must read the Keychain truth.
            signIn.refreshSession()
            step = signIn.sessionExists ? .confirm : .signIn
        }
        // A handoff can land while the sheet is already up (a second click
        // in the browser) — take the newest link in place.
        .onChange(of: app.pendingAddLink) { _, pending in
            if pending != nil, !busy { consumePendingLink() }
        }
        // A sign-in landing through the doors carries straight on into the
        // join — both signals, because a restore flips the session and
        // settles the phase in one turn while an anchor sign-in settles its
        // phase only after the account peek.
        .onChange(of: signIn.sessionExists) { _, _ in proceedAfterSignIn() }
        .onChange(of: signIn.phase) { _, _ in proceedAfterSignIn() }
        .task(id: origin) { await preview.load(origin: origin) }
    }

    // ---- the space's face + the anti-spoofing line ---------------------------

    /// Once a valid link names a space we can read: its photo + name, so the
    /// member sees WHICH space before joining.
    @ViewBuilder private var spaceChip: some View {
        if linkValid, !preview.name.isEmpty {
            HStack(spacing: 10) {
                if let data = preview.photo, let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                }
                Text(preview.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
            }
        }
    }

    /// Quiet, and only for a space outside Eleven's own hosting (custom domain
    /// / self-hosted) — where its address is worth a glance (SpaceNaming).
    @ViewBuilder private var whereLine: some View {
        let line = linkValid ? (origin.map { SpaceNaming.whereLine(origin: $0) } ?? "") : ""
        if !line.isEmpty {
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // ---- the plain confirm (signed in, or anonymous by choice) --------------

    private var confirmStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing.map { AddFromLinkCopy.alreadyInTitle(space: $0.displayName) } ?? "Add a space from a link")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            spaceChip
            Text(existing.map { AddFromLinkCopy.alreadyInBody(name: $0.screenName) } ?? hint ?? confirmBody)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            whereLine
            linkField
            errorLine
            HStack {
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Spacer()
                Button {
                    add()
                } label: {
                    HStack(spacing: 6) {
                        if busy { ProgressView().controlSize(.small) }
                        if let existing {
                            Text(AddFromLinkCopy.alreadyInOpen(space: existing.displayName))
                        } else {
                            Text(busy ? "Joining…" : "Add Space")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                // 🤖 Enabled for anything typed, so a link that doesn't
                // work gets its reason inline instead of a dead button.
                .disabled(busy || trimmed.isEmpty)
            }
        }
    }

    private var confirmBody: String {
        // Signed in: the standing pitch, now per account state. Only ever
        // reached signed out by choosing to (the warning step), and then the
        // copy says exactly that.
        let state: AddLinkAccountState = chosenAnonymous ? .signedOut : accountState
        return linkValid ? AddFromLinkCopy.body(spaceName: spaceName, device: "Mac", state: state)
                         : AddFromLinkCopy.pasteBody(device: "Mac", state: state)
    }

    // ---- sign in first (the default when signed out) ------------------------

    private var signInStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Add a space from a link")
                    .font(.headline)
                Spacer()
                moreMenu
            }
            spaceChip
            Text(hint ?? (linkValid ? AddFromLinkCopy.signInFirstBody(spaceName: spaceName)
                                    : AddFromLinkCopy.signInFirstPasteBody))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            whereLine
            linkField
            if case .failed(let msg) = signIn.phase {
                Label(msg, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if signIn.phase == .browser {
                Text("Finishing sign-in in your browser…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Group {
                if signIn.sessionExists || signIn.phase == .syncing {
                    // Landed (or restoring) — the join is about to take over.
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Signing in")
                } else {
                    MacSignInDoors(model: signIn)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            HStack {
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(signIn.phase.busy)
                Spacer()
            }
        }
    }

    // The "…" menu: the one way off the sign-in-first path — to the warning
    // step, never straight into an anonymous join.
    private var moreMenu: some View {
        Menu {
            Button(AddFromLinkCopy.continueWithoutSigningIn) {
                step = .withoutSigningIn
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3) // a ≥24pt target (WCAG 2.2 target size)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(AddFromLinkCopy.moreOptionsLabel)
        .accessibilityLabel(AddFromLinkCopy.moreOptionsLabel)
        .disabled(signIn.phase.busy)
    }

    // ---- the in-between step before an anonymous join ----------------------

    private var withoutSigningInStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(AddFromLinkCopy.withoutSigningInTitle, systemImage: "exclamationmark.triangle")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(AddFromLinkCopy.withoutSigningInBody(spaceName: spaceName, device: "Mac"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(AddFromLinkCopy.continueWithoutSigningIn) {
                    // Onto the plain confirm step — its copy now says "this
                    // Mac only", and it's where the join's progress and any
                    // error land (with the field, if the link needs fixing).
                    chosenAnonymous = true
                    step = .confirm
                    if linkValid { add() }
                }
                Spacer()
                Button(AddFromLinkCopy.signInInstead) { step = .signIn }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var linkField: some View {
        TextField("https://11ch.at/…", text: $link)
            .textFieldStyle(.roundedBorder)
            .disabled(busy)
            .onSubmit { if step == .confirm { add() } }
            .onChange(of: link) { _, _ in error = nil } // the reason waits for the next try
            .accessibilityLabel(AddFromLinkCopy.fieldLabel)
    }

    @ViewBuilder private var errorLine: some View {
        if let error {
            // 🤖 Red on the icon only: system red footnote text falls under
            // WCAG AA's 4.5:1, so the words stay primary (and the icon means
            // it's never colour alone).
            Label {
                Text(error).foregroundStyle(.primary)
            } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // ---- acts ---------------------------------------------------------------

    /// A sign-in from this sheet landed: carry on into the join (waiting out
    /// a busy phase so the restored rail is in hand). If the restore just
    /// brought back the very space this invite is for, open it instead of
    /// spending the invite on a duplicate member. A sealed account joins all
    /// the same — the vault push parks until the member unlocks, and the
    /// unlock's merge pushes this space up then.
    private func proceedAfterSignIn() {
        guard step == .signIn, signIn.sessionExists, !signIn.phase.busy, !busy else { return }
        step = .confirm
        guard linkValid else { return } // signed in now; the field still needs a link
        if let existing {
            openExisting(existing) // the restore brought this space back: open it as you
            return
        }
        add()
    }

    /// Cancel is the member saying no: forget the parked invite. (Closing
    /// any other way — quitting — keeps it for the next launch.)
    private func cancel() {
        if let arrivedLink { PendingInviteStore.shared.clear(ifLink: arrivedLink) }
        dismiss()
    }

    /// Opens a space you're already in through the link: a chat link joins
    /// that chat as you, a co-admin link promotes you, anything else just
    /// opens the space (SpaceClaim.adopt). Never a second membership — a
    /// claim here would mint a new keypair and addInstance would save it
    /// over who you are in this space, on every device.
    private func openExisting(_ inst: SavedInstance) {
        guard !busy else { return }
        let link = trimmed
        // An open join link has nothing to adopt: you're in, so just open it.
        if parseAskLink(link) != nil {
            app.selection = app.chats.first(where: { $0.origin?.absoluteString == inst.origin })?.id ?? app.selection
            PendingInviteStore.shared.clear(ifLink: link)
            if let arrivedLink { PendingInviteStore.shared.clear(ifLink: arrivedLink) }
            dismiss()
            return
        }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                let outcome = try await SpaceClaim.adopt(link: link, as: inst)
                app.selection = app.chats.first(where: { $0.origin?.absoluteString == inst.origin })?.id
                    ?? app.selection
                if case .openThread(let tid) = outcome {
                    // Parks until the space's threads are in hand (the same
                    // seam a notification tap uses).
                    app.nativeOpenThread = tid
                }
                // 🤖 Adopted as you: the invite is used up, like a join.
                PendingInviteStore.shared.clear(ifLink: link)
                if let arrivedLink { PendingInviteStore.shared.clear(ifLink: arrivedLink) }
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open that space."
                busy = false
            }
        }
    }

    /// The name you already go by in another space, carried to this one.
    private var carriedName: String {
        app.instancesInRailOrder().first(where: { !$0.isArchived })?.screenName ?? app.instances.first?.screenName ?? ""
    }

    /// An open join link let us in (approved, or straight in).
    private func joined(_ inst: SavedInstance) {
        app.addInstance(inst) // Keychain + rail + select + vault push (a no-op signed out)
        PendingInviteStore.shared.clear(ifLink: trimmed)
        if let arrivedLink { PendingInviteStore.shared.clear(ifLink: arrivedLink) }
        dismiss()
    }

    private func add() {
        if let existing { openExisting(existing); return } // never claim twice
        guard !busy else { return }
        // 🤖 The shared check (InviteLinkInput) — it unwraps a pasted
        // elevenmessenger://add link and says WHY a link won't work.
        let trimmed: String
        switch InviteLinkInput.check(self.trimmed) {
        case .empty:
            return
        case .invalid(let problem):
            let message = InviteLinkInput.message(problem)
            error = message
            AccessibilityNotification.Announcement(message).post()
            return
        case .valid(let link):
            trimmed = link
        }
        if let ask = parseAskLink(trimmed) {
            step = .ask(ask) // the ask step takes it from here
            return
        }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                // Carry the name you already go by; an add-device link's own
                // "~name" (or "Me") wins inside the claim when this is empty.
                let inst = try await SpaceClaim.claim(setupLink: trimmed, screenName: carriedName)
                app.addInstance(inst) // Keychain + rail + select + vault push (a no-op signed out)
                PendingInviteStore.shared.clear(ifLink: trimmed)
                if let arrivedLink { PendingInviteStore.shared.clear(ifLink: arrivedLink) }
                dismiss()
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn't add that space."
                busy = false
            }
        }
    }
}
