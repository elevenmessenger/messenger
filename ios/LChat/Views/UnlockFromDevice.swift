import LChatCore
import SwiftUI

// 🤖 Unlocking saved spaces on this iPhone, and allowing another device to
// do the same: the sealed landing's doors, the account menu's "Unlock your
// spaces" sheet, and the approval screen. The design is the signed-off flow 7
// mockup (2026-12-07) with mockup 11's locked screen: one message, one button
// picked by what the account has, one quiet link to the rest, and approving on a screen of
// its own rather than a card in a list. Shared copy + exchange views live in
// LChatCore (HomeApprovalCopy / HomeApprovalViews), so the Mac says the same.

extension HomeSignInModel {
    /// Look again when this device is signed in with no key (SealedRecheck):
    /// if nothing was ever saved, or this device can open what is, there was
    /// no lock. At launch, on coming back, and from the unlock screen.
    func recheckSealed(into app: AppState) async {
        switch await SealedRecheck.shared.run() {
        case .fresh:
            HomeSync.pushSoon(instances: app.instances)
        case .unlocked(let session, let contents):
            mergeVault(contents, into: app)
            await HomeSync.ensureDeviceWrap(session: session)
        default:
            break
        }
    }

    /// 🤖 The passkey signed them in and didn't open the list (PasskeyOpening).
    /// Signed in is still signed in: land it like any other sign-in, on this
    /// phone's own key if it has one, else on the locked screen with the other
    /// ways in. Someone already signed in keeps that, and is told.
    @available(iOS 18.0, *)
    func passkeyDidntOpen(_ opening: PasskeyOpening, _ result: HomeAuth.Result, into app: AppState) async -> Phase {
        var line = "That sign-in doesn't unlock these spaces."
        if case .wrongKey = opening {
            // In practice a password manager that answers differently here.
            LockedOut.notePasskeyTried(result.credentialID)
            line = "That sign-in couldn't unlock your spaces. If you're offered a choice, pick the Apple Passwords option (Face ID)."
        }
        guard LockedOut.signsIn(over: HomeSessionStore.load(), expired: SealedRecheck.shared.state == .expired) else {
            readWays() // the button may change
            return .failed(line)
        }
        return await finishAnchor(HomeClient.AnchorFinish(token: result.token, proof: result.proof, created: false),
                                  method: .passkey, into: app)
    }
}

/// Signed in with no key, but home no longer knows the sign-in: nothing that
/// needs it can work, so `expired` stands in for what a locked session shows.
/// Its own view so only this follows SealedRecheck.
struct SignInExpiredGate<Current: View, Expired: View>: View {
    @ObservedObject var model: HomeSignInModel
    @ObservedObject private var recheck = SealedRecheck.shared
    @ViewBuilder var current: () -> Current
    @ViewBuilder var expired: () -> Expired

    init(model: HomeSignInModel, @ViewBuilder current: @escaping () -> Current,
         @ViewBuilder expired: @escaping () -> Expired) {
        self.model = model
        self.current = current
        self.expired = expired
    }

    var body: some View {
        if model.sessionSealed && recheck.state == .expired { expired() } else { current() }
    }
}

struct SignInExpiredLine: View {
    var body: some View {
        Text(SealedRecheck.expiredLine())
            .font(.callout).foregroundStyle(ReadableColor.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
    }
}

/// Home ended this phone's sign-in: say so, one door, and the other doors (and
/// a link) in one sheet. The locked screen's shape (mockup 11).
struct SignedOutScreen: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    @State private var othersOpen = false
    @State private var link: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 12)
            if !typeSize.isAccessibilitySize {
                Image("ElevenMark").resizable()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityHidden(true)
            }
            Group {
                if case .failed(let msg) = model.phase { Text(msg) } else { Text(SealedRecheck.expiredLine()) }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 32)
            Spacer(minLength: 24)
            SignInDoors(model: model, shown: .lead(others: { othersOpen = true }))
        }
        .padding(.vertical, 16)
        .readableColors()
        .sheet(isPresented: $othersOpen, onDismiss: {
            if let link { app.offerInvite(link) }
            link = nil
        }) { others }
    }

    private var others: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if case .failed(let msg) = model.phase {
                        Text(msg).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    SignInDoors(model: model, inset: 0, shown: .rest)
                    NavigationLink {
                        ScrollView {
                            AddFromLinkField(onLink: { link = $0; othersOpen = false }, showsHeading: false).padding(20)
                        }
                        .navigationTitle(AddFromLinkCopy.addFromLinkTitle)
                        .navigationBarTitleDisplayMode(.inline)
                    } label: { // the height inside the label, so it takes the tap
                        Text(AddFromLinkCopy.addFromLinkTitle).font(.subheadline.weight(.medium)).frame(minHeight: 44)
                    }
                }
                .padding(20)
                .readableColors()
            }
            .navigationTitle("Other ways to sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { othersOpen = false } }
            }
        }
    }
}

/// The locked screen (LChatCore UnlockScreen) with this app's acts behind it.
struct UnlockDoors: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    /// A screen of its own: the mark, the message in the middle, the button at
    /// the bottom. Otherwise it sits inside a sheet that has a title.
    var fills = false
    /// Off where dropping the session would strand what's on screen, or the
    /// spaces list has its own way to add one.
    var offersSwitchAccount = true
    @State private var addingLink = false
    @State private var addedLink: String?

    var body: some View {
        UnlockScreen(host: host, requester: model.approval, mark: fills ? Image("ElevenMark") : nil,
                     showsTitle: fills, fills: fills,
                     primaryStyle: DoorButtonStyle(prominent: true), secondaryStyle: DoorButtonStyle(prominent: false))
            .sheet(isPresented: $addingLink, onDismiss: {
                if let addedLink { app.offerInvite(addedLink) }
                addedLink = nil
            }) { AddFromLinkPasteSheet { addedLink = $0 } }
    }

    private var host: UnlockHost {
        var h = UnlockHost(look: model.sealedLook, doors: model.phraseDoors, instances: { app.instances },
                           recheck: { await model.recheckSealed(into: app) }, readWays: model.readWays,
                           askAnotherDevice: { model.askForApproval(into: app) },
                           usePasskey: { Task { await model.signIn(into: app) } },
                           usePhrase: { try await model.unlockWithPhrase($0, into: app) })
        h.busy = model.phase.busy
        h.opening = model.phase == .syncing
        if case .failed(let msg) = model.phase { h.status = msg }
        if offersSwitchAccount {
            h.addFromLink = { addingLink = true }
            h.switchAccount = { model.switchAccount() }
        }
        return h
    }
}

// 🤖 The spaces home's "Unlock your spaces" (account menu, sealed session):
// the same sealed landing as first run, in a sheet, that closes itself once
// unlocked.
struct UnlockSpacesSheet: View {
    @ObservedObject var model: HomeSignInModel
    @ObservedObject private var recheck = SealedRecheck.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // The locked screen says its own; the sign-in doors don't.
                    if case .failed(let msg) = model.phase, recheck.state == .expired {
                        Label(msg, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    SignInDoors(model: model, offersSwitchAccount: false)
                }
            }
            .navigationTitle("Unlock your spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        model.approval.cancel()
                        dismiss()
                    }
                }
            }
        }
        .onChange(of: model.sessionSealed) { _, sealed in
            if !sealed { dismiss() }
        }
    }
}

// 🤖 The approval screen: RootView presents it by itself once per new
// request (and from the account menu or a tapped push). "Later" only puts it
// away; saying no is "Not me".
struct ApproveDeviceSheet: View {
    @ObservedObject var inbox: ApprovalInbox

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    ApprovalScreen(inbox: inbox,
                                   primaryStyle: DoorButtonStyle(prominent: true),
                                   secondaryStyle: DoorButtonStyle(prominent: false),
                                   onClose: { inbox.close() })
                        .padding(.horizontal, 24)
                        .padding(.vertical, 16)
                        // At least the sheet's height, never at most: the
                        // largest text scrolls rather than being cut off.
                        .frame(minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(inbox.state.isActive ? "Later" : "Close") { inbox.close() }
                }
            }
        }
    }
}
