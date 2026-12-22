import LChatCore
import SwiftUI

// 🤖 Unlocking saved spaces on this iPhone, and allowing another device to
// do the same: the sealed landing's doors, the account menu's "Unlock your
// spaces" sheet, and the approval screen. The design is the signed-off flow 7
// mockup (2026-12-07): one lead button picked by what the account actually
// has, the rest behind "Other ways to unlock", and approving on a screen of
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
            .font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
    }
}

/// The sealed landing's ways in. A passkey leads when the vault holds a
/// passkey wrap (one Face ID glance beats fetching another device);
/// otherwise another device leads. While a request is live the exchange has
/// the card to itself.
struct UnlockDoors<PasskeyDoor: View>: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    @ObservedObject var requester: ApprovalRequester
    @ObservedObject private var recheck = SealedRecheck.shared
    /// SignInDoors' own passkey door (its ceremony + spinner), lead or row.
    @ViewBuilder var passkey: (_ leading: Bool) -> PasskeyDoor
    var openPhrase: () -> Void
    @State private var showOthers = false
    @State private var lockedOut = false
    /// The way picked on the "No other device" sheet, run once it has gone.
    @State private var picked: (() -> Void)?

    init(model: HomeSignInModel, requester: ApprovalRequester,
         @ViewBuilder passkey: @escaping (_ leading: Bool) -> PasskeyDoor, openPhrase: @escaping () -> Void) {
        self.model = model
        self.requester = requester
        self.passkey = passkey
        self.openPhrase = openPhrase
    }

    /// Nobody could look for the saved spaces: trying again leads.
    private var retryLeads: Bool { recheck.state == .failed }
    private var passkeyLeads: Bool { model.sealedPasskey && !retryLeads }
    /// Offer the passkey row unless the vault is known to hold no passkey
    /// wrap — an unanswered read must never hide a way in.
    private var offersPasskey: Bool { !model.sealedOptionsKnown || model.sealedPasskey }
    /// 🤖 A phrase never folds behind "Other ways to unlock": it works
    /// anywhere, so it stays in the open (David, 2026-12: with no other device
    /// in reach, "Unlock from another device" read as the only way in).
    private var hasOthers: Bool { retryLeads || offersPasskey }
    private var checking: Bool { recheck.state == .checking || recheck.state == .unknown }

    var body: some View {
        VStack(spacing: 12) {
            if requester.state.isLive {
                ApprovalRequestPanel(model: requester, deviceNoun: DeviceName.current,
                                     primaryStyle: DoorButtonStyle(prominent: true),
                                     secondaryStyle: DoorButtonStyle(prominent: false))
            } else if checking {
                ProgressView(SealedRecheck.checkingLine).font(.callout).padding(.vertical, 12)
            } else {
                if LockedOut.newKeyElsewhere { LockoutLine("fresh.elsewhere", ["device": DeviceName.current]) }
                if retryLeads { retry } else if passkeyLeads { passkey(true) } else { deviceButton(prominent: true) }
                // The last attempt's closing line ("said no", "timed out"…).
                ApprovalRequestPanel(model: requester, deviceNoun: DeviceName.current,
                                     primaryStyle: DoorButtonStyle(prominent: true),
                                     secondaryStyle: DoorButtonStyle(prominent: false))
                if model.sealedPhrase {
                    Button(action: openPhrase) {
                        Label(PhraseCopy.t("sealed.phrase"), systemImage: "character.textbox")
                    }
                    .buttonStyle(DoorButtonStyle(prominent: false))
                    .disabled(model.phase.busy)
                }
                if showOthers {
                    if passkeyLeads || retryLeads { deviceButton(prominent: false) }
                    if !passkeyLeads && offersPasskey { passkey(false) }
                } else if hasOthers {
                    Button(HomeApprovalCopy.otherWays) { showOthers = true }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
            }
            // 🤖 Never a dead end: this is here whatever the account has.
            if requester.state.isLive || !checking {
                NoOtherDeviceLink(requester: requester) { lockedOut = true }
            }
        }
        .sheet(isPresented: $lockedOut, onDismiss: {
            picked?()
            picked = nil
        }) {
            LockedOutSheet(model: model,
                           usePasskey: { picked = { Task { await model.signIn(into: app) } } },
                           usePhrase: { picked = openPhrase })
        }
        // Say "locked" only once that's known. Runs again if the answer is
        // dropped (another sign-in landed while looking).
        .task(id: recheck.state == .unknown) {
            if recheck.state == .unknown { await model.recheckSealed(into: app) }
        }
    }

    @ViewBuilder private var retry: some View {
        Text(SealedRecheck.failedLine)
            .font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        Button(SealedRecheck.tryAgain) { Task { await model.recheckSealed(into: app) } }
            .buttonStyle(DoorButtonStyle(prominent: true))
            .disabled(model.phase.busy)
    }

    private func deviceButton(prominent: Bool) -> some View {
        Button {
            model.askForApproval(into: app)
        } label: {
            HStack(spacing: 8) {
                if requester.starting {
                    ProgressView().controlSize(.small).tint(prominent ? .white : nil)
                } else {
                    Image(systemName: "laptopcomputer.and.iphone").accessibilityHidden(true)
                }
                Text(requester.hasAttempted ? HomeApprovalCopy.askAgain : HomeApprovalCopy.startButton)
            }
        }
        .buttonStyle(DoorButtonStyle(prominent: prominent))
        .disabled(requester.starting || model.phase.busy)
    }
}

// 🤖 The spaces home's "Unlock your spaces" (account menu, sealed session):
// the same sealed landing as first run, in a sheet, that closes itself once
// unlocked.
struct UnlockSpacesSheet: View {
    @ObservedObject var model: HomeSignInModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SignInExpiredGate(model: model) {
                        Text("Your spaces are locked on this \(DeviceName.current). Unlock them once and it'll remember.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .padding(.top, 8)
                    } expired: { EmptyView() } // the doors say why
                    if case .failed(let msg) = model.phase {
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
            ScrollView {
                ApprovalScreen(inbox: inbox,
                               primaryStyle: DoorButtonStyle(prominent: true),
                               secondaryStyle: DoorButtonStyle(prominent: false),
                               onClose: { inbox.close() })
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .containerRelativeFrame(.vertical, alignment: .center) { h, _ in max(h - 32, 0) }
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
