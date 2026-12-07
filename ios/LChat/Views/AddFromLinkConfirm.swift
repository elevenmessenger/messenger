import LChatCore
import SwiftUI

// 🤖 The iOS receiver's confirm card (web→app handoff — the Mac
// AddFromLinkSheet's sibling): an invite link that arrived from OUTSIDE the
// app (the join page's "Open in the app" scheme, or a universal link on an
// instance subdomain) pre-fills this sheet — it never auto-joins; a tap here
// is the confirming act for any URL that came from elsewhere.
// Deliberately NO editable field: the link reaching this card is already
// validated — arrived from outside, or pasted into the "Add from a link"
// field (AddFromLinkField), which checks it first. SpaceClaim handles all three link shapes
// (member/setup invites, DM invites, add-device links) with no webview; the
// secret in the #fragment never reaches any server.
//
// Signing in is the default path (Paul, 2026-09-24). Signed out, the card
// leads with the sign-in doors — the SAME SignInDoors the first-run screen
// runs, one door at a time — and the moment a sign-in lands the join
// proceeds on its own and the space rides the vault push like any other add.
// Joining anonymously is the deliberate "…" choice, and it passes through an
// in-between warning first: without an account the space lives on this
// device alone. The copy (AddFromLinkCopy, shared with the Mac) never claims
// a sync that won't happen.
struct AddFromLinkConfirm: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var signIn: HomeSignInModel
    @Environment(\.dismiss) private var dismiss
    let link: String
    /// Called after the claim persisted (app.add ran) — RootView selects the
    /// new space and drops the pending link. Also called with an EXISTING
    /// space when a sign-in from this sheet just restored the one the invite
    /// is for (opening it beats spending the invite on a duplicate member).
    /// The thread id, when present, is a chat the invite opened as you (a
    /// "message me" link adopted by an existing member) — open straight to it.
    let onAdded: (SavedInstance, String?) -> Void
    /// 🤖 The member said Cancel — RootView forgets the parked invite. Any
    /// other way this card goes away (backgrounded, killed, swiped down)
    /// keeps it, so it can be offered again.
    let onCancel: () -> Void

    private enum Step { case confirm, signIn, withoutSigningIn }
    @State private var step: Step
    // Whether the sheet opened signed-out: sizes it for the doors (and the
    // email door's steps) for its whole life, so a landing sign-in doesn't
    // yank the detent mid-join.
    private let openedSignedOut: Bool
    @State private var busy = false
    @State private var error: String?
    // 🤖 The space's own name + photo (its public branding, read from the
    // destination — not from the link), so the card says "Join Family?"
    // instead of naming an address. Unknown (sealed / unreachable) → neutral.
    @StateObject private var preview = InviteSpacePreview()
    // 🤖 An open join link (`/ask#l=…`) asks to join instead of claiming:
    // the card is AskToJoinCard, driven by this model (inert otherwise).
    @StateObject private var knock: JoinKnockModel

    init(link: String, signIn: HomeSignInModel, onAdded: @escaping (SavedInstance, String?) -> Void,
         onCancel: @escaping () -> Void = {}) {
        self.link = link
        self.signIn = signIn
        self.onAdded = onAdded
        self.onCancel = onCancel
        _knock = StateObject(wrappedValue: JoinKnockModel(link: parseAskLink(link)))
        // The doors (Apple / email / OIDC / passkey) are gated to iOS 18 with
        // the first-run screen; below that the anonymous join is the only
        // path, and the confirm card's signed-out copy says so honestly.
        var canSignIn = false
        if #available(iOS 18.0, *) { canSignIn = true }
        let signedOut = !signIn.sessionExists
        openedSignedOut = signedOut && canSignIn
        _step = State(initialValue: openedSignedOut ? .signIn : .confirm)
    }

    private var origin: String? { linkOrigin(link) }
    private var isAskLink: Bool { parseAskLink(link) != nil }
    private var spaceName: String { preview.name }

    /// The identity this device already holds for the invite's space, if
    /// any — then the sheet opens it as you and never claims (flow 4, P0-6).
    private var existing: SavedInstance? { savedInstance(forInviteLink: link, in: app.instances) }

    private var accountState: AddLinkAccountState {
        AddLinkAccountState(sessionExists: signIn.sessionExists, sessionSealed: signIn.sessionSealed)
    }

    var body: some View {
        ScrollView {
            Group {
                switch step {
                case .confirm:
                    if let existing { alreadyInCard(existing) } else if isAskLink { askCard } else { confirmCard }
                case .signIn: signInCard
                case .withoutSigningIn: withoutSigningInCard
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(openedSignedOut ? [.large] : [.medium, .large])
        // Mid-join (or mid-ceremony) a swipe-away would strand the claim's
        // result with no card to land on.
        .interactiveDismissDisabled(busy || signIn.phase.busy)
        // A sign-in landing through the doors carries straight on into the
        // join — both signals, because a passkey restore flips the session
        // and settles the phase in one turn while an anchor sign-in settles
        // its phase only after the account peek.
        .onChange(of: signIn.sessionExists) { _, _ in proceedAfterSignIn() }
        .onChange(of: signIn.phase) { _, _ in proceedAfterSignIn() }
        .task(id: origin) { await preview.load(origin: origin) }
    }

    // ---- the space's face + the anti-spoofing line ---------------------------

    /// The space's photo when it has one, else the generic add-a-space glyph.
    @ViewBuilder private var spaceFace: some View {
        if let data = preview.photo, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .accessibilityHidden(true) // the heading names the space
        } else {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
    }

    /// Quiet, and only for a space outside Eleven's own hosting (custom domain
    /// / self-hosted) — the one case where its address is worth a glance
    /// (SpaceNaming.whereLine; the web join card's twin).
    @ViewBuilder private var whereLine: some View {
        let line = origin.map { SpaceNaming.whereLine(origin: $0) } ?? ""
        if !line.isEmpty {
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    // ---- the plain confirm (signed in, or anonymous by choice) --------------

    private var confirmCard: some View {
        VStack(spacing: 14) {
            spaceFace
            Text(AddFromLinkCopy.title(spaceName: spaceName))
                .font(.title3.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(AddFromLinkCopy.body(spaceName: spaceName, device: DeviceName.current, state: accountState))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            whereLine
            errorLine
            Button(action: add) {
                HStack(spacing: 6) {
                    if busy { ProgressView().controlSize(.small) }
                    Text(busy ? "Joining…" : "Add Space")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy)
            Button("Cancel", action: cancel)
                .disabled(busy)
        }
    }

    // ---- 🤖 an open join link: ask (or join), then wait -------------------------

    private var askCard: some View {
        AskToJoinCard(model: knock, spaceName: spaceName, suggestedName: carriedName,
                      face: { spaceFace }, onClose: cancel)
            .task(id: link) {
                knock.onJoined = { inst in
                    app.add(inst) // Keychain + list + vault push (a no-op signed out)
                    onAdded(inst, nil)
                }
                await knock.start()
            }
            .onDisappear { knock.stop() } // the request stays parked; the app's foreground check finishes it
    }

    // ---- already in this space (flow 4) ---------------------------------------

    private func alreadyInCard(_ inst: SavedInstance) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(AddFromLinkCopy.alreadyInTitle(space: inst.displayName))
                .font(.title3.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(AddFromLinkCopy.alreadyInBody(name: inst.screenName))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            errorLine
            Button { openExisting(inst) } label: {
                HStack(spacing: 6) {
                    if busy { ProgressView().controlSize(.small) }
                    Text(AddFromLinkCopy.alreadyInOpen(space: inst.displayName))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy)
            Button("Cancel", action: cancel)
                .disabled(busy)
        }
    }

    // ---- sign in first (the default when signed out) ------------------------

    private var signInCard: some View {
        VStack(spacing: 14) {
            HStack {
                Spacer()
                moreMenu
            }
            spaceFace
            Text(AddFromLinkCopy.title(spaceName: spaceName))
                .font(.title3.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(AddFromLinkCopy.signInFirstBody(spaceName: spaceName))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            whereLine
            if case .failed(let msg) = signIn.phase {
                Label(msg, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if signIn.sessionExists || signIn.phase == .syncing {
                // Landed (or restoring) — the join is about to take over.
                ProgressView()
                    .padding(.vertical, 12)
                    .accessibilityLabel("Signing in")
            } else {
                SignInDoors(model: signIn, inset: 0) // the card already pads
                    .padding(.top, 6)
            }
            Button("Cancel", action: cancel)
                .disabled(signIn.phase.busy)
                .padding(.top, 4)
        }
    }

    // The "…" menu: the one way off the sign-in-first path. A Menu, not a
    // button, so it reads as "more options" — and the choice it holds leads
    // to the warning step, never straight into an anonymous join.
    private var moreMenu: some View {
        Menu {
            Button(AddFromLinkCopy.continueWithoutSigningIn) {
                step = .withoutSigningIn
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(AddFromLinkCopy.moreOptionsLabel)
        .disabled(signIn.phase.busy)
    }

    // ---- the in-between step before an anonymous join ----------------------

    private var withoutSigningInCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(AddFromLinkCopy.withoutSigningInTitle)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(AddFromLinkCopy.withoutSigningInBody(spaceName: spaceName, device: DeviceName.current))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                step = .signIn
            } label: {
                Text(AddFromLinkCopy.signInInstead).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button {
                // Onto the plain confirm card — its signed-out copy is the
                // honest one ("this iPhone only"), and it's where the join's
                // progress and any error land, with a retry to hand.
                step = .confirm
                add()
            } label: {
                Text(AddFromLinkCopy.continueWithoutSigningIn).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    @ViewBuilder private var errorLine: some View {
        if let error {
            Text(error)
                .font(.footnote)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
        }
    }

    // ---- acts ---------------------------------------------------------------

    private func cancel() {
        onCancel()
        dismiss()
    }

    /// A sign-in from this sheet landed: carry on into the join. Waits out a
    /// busy phase (an anchor sign-in's account peek, a restore) so the check
    /// below sees the restored list. If the restore just brought back the
    /// very space this invite is for, open that instead of claiming again.
    /// A sealed account joins all the same — the vault push parks until the
    /// member unlocks, and the unlock's merge pushes this space up then.
    private func proceedAfterSignIn() {
        guard step == .signIn, signIn.sessionExists, !signIn.phase.busy, !busy else { return }
        step = .confirm
        if let existing {
            openExisting(existing) // the restore brought this space back: open it as you
            return
        }
        add()
    }

    /// Opens a space you're already in through the invite: a chat link joins
    /// that chat as you, a co-admin link promotes you, anything else just
    /// opens the space (SpaceClaim.adopt). Never a second membership.
    private func openExisting(_ inst: SavedInstance) {
        guard !busy else { return }
        // An open join link has nothing to adopt: you're in, so just open it.
        if isAskLink { onAdded(inst, nil); return }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                switch try await SpaceClaim.adopt(link: link, as: inst) {
                case .open, .promoted: onAdded(inst, nil)
                case .openThread(let tid): onAdded(inst, tid)
                }
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn't open that space."
                busy = false
            }
        }
    }

    /// The name you already go by in another space, carried to this one.
    private var carriedName: String {
        app.instances.first(where: { !$0.isArchived })?.screenName ?? app.instances.first?.screenName ?? ""
    }

    private func add() {
        if let existing { openExisting(existing); return } // never claim twice
        if isAskLink { step = .confirm; return } // the ask card takes it from here
        guard !busy else { return }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                // Carry the name you already go by; an add-device link's own
                // "~name" (or "Me") wins inside the claim when this is empty.
                let inst = try await SpaceClaim.claim(setupLink: link, screenName: carriedName)
                app.add(inst) // Keychain + list + vault push (a no-op signed out)
                onAdded(inst, nil) // RootView: select + dismiss the pending link
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn't add that space."
                busy = false
            }
        }
    }
}
