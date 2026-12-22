import AppKit
import LChatCore
import SwiftUI
import UserNotifications

// 🤖 Unlocking saved spaces on this Mac, and allowing another device to do
// the same — iOS's UnlockFromDevice.swift in the Mac idiom. The design is the
// signed-off flow 7 mockup (2026-12-07): one lead button picked by what the
// account has (a passkey when there is one, else another device), the rest
// behind "Other ways to unlock", and approving on a screen of its own, never
// inline above the chat.

extension SealedRecheck {
    /// Look again when this Mac is signed in with no key: if nothing was ever
    /// saved, or this Mac can open what is, there was no lock. On becoming
    /// active (launch included) and from the unlock buttons.
    func run(into app: MacAppState) async {
        switch await run() {
        case .fresh:
            app.syncHome()
        case .unlocked(let session, let contents):
            _ = app.applyVault(contents.servers, removed: contents.removed)
            app.syncHome()
            await HomeSync.ensureDeviceWrap(session: session)
        default:
            break
        }
    }
}

/// iOS's SignInExpiredGate: home no longer knows this keyless sign-in, so
/// `expired` stands in for what a locked session shows.
struct MacSignInExpiredGate<Current: View, Expired: View>: View {
    @ObservedObject var model: MacHomeSignIn
    @ObservedObject private var recheck = SealedRecheck.shared
    @ViewBuilder var current: () -> Current
    @ViewBuilder var expired: () -> Expired

    init(model: MacHomeSignIn, @ViewBuilder current: @escaping () -> Current,
         @ViewBuilder expired: @escaping () -> Expired) {
        self.model = model
        self.current = current
        self.expired = expired
    }

    var body: some View {
        if model.sessionSealed && recheck.state == .expired { expired() } else { current() }
    }
}

struct MacSignInExpiredLine: View {
    var body: some View {
        Text(SealedRecheck.expiredLine(deviceNoun: "Mac"))
            .font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The sealed ways in, wherever a locked Mac offers them (first-run card,
/// Settings, a locked space's pane). While a request is live the exchange has
/// the space to itself.
struct MacUnlockDoors: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @ObservedObject var requester: ApprovalRequester
    @ObservedObject private var recheck = SealedRecheck.shared
    @State private var showOthers = false
    @State private var phraseOpen = false
    @State private var lockedOut = false
    /// The way picked on the "No other device" sheet, run once it has gone:
    /// two sheets can't be up on one window.
    @State private var picked: (() -> Void)?

    init(model: MacHomeSignIn, requester: ApprovalRequester) {
        self.model = model
        self.requester = requester
    }

    /// Nobody could look for the saved spaces: trying again leads.
    private var retryLeads: Bool { recheck.state == .failed }
    private var passkeyLeads: Bool { model.sealedPasskey && !retryLeads }
    /// Offer the passkey unless the vault is known to hold no passkey wrap.
    private var offersPasskey: Bool { !model.sealedOptionsKnown || model.sealedPasskey }
    private var checking: Bool { recheck.state == .checking || recheck.state == .unknown }

    var body: some View {
        VStack(spacing: 10) {
            if requester.state.isLive {
                panel
            } else if checking {
                ProgressView(SealedRecheck.checkingLine).controlSize(.small).font(.callout)
            } else if recheck.state == .expired {
                signInAgain
            } else {
                if LockedOut.newKeyElsewhere { LockoutLine("fresh.elsewhere", ["device": "Mac"]) }
                if retryLeads { retry } else if passkeyLeads { passkeyButton(prominent: true) } else {
                    deviceButton(prominent: true)
                }
                panel // the last attempt's closing line, if any
                // 🤖 The phrase stays in the open; it never folds
                // (iOS UnlockDoors says why).
                MacSealedPhraseDoor(model: model, open: $phraseOpen) // only when the account has one
                if showOthers {
                    if passkeyLeads || retryLeads { deviceButton(prominent: false) }
                    if !passkeyLeads && offersPasskey { passkeyButton(prominent: false) }
                } else if retryLeads || offersPasskey {
                    Button(HomeApprovalCopy.otherWays) { showOthers = true }
                        .buttonStyle(.link)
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
            MacLockedOutSheet(model: model,
                              usePasskey: { picked = { Task { await model.signIn(into: app) } } },
                              usePhrase: { picked = { phraseOpen = true } })
        }
        // Say "locked" only once that's known. Runs again if the answer is
        // dropped (another sign-in landed while looking).
        .task(id: recheck.state == .unknown) {
            if recheck.state == .unknown { await recheck.run(into: app) }
        }
    }

    @ViewBuilder private var retry: some View {
        Text(SealedRecheck.failedLine)
            .font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        Button(SealedRecheck.tryAgain) { Task { await recheck.run(into: app) } }
            .buttonStyle(MacDoorButtonStyle(prominent: true))
            .disabled(model.phase.busy)
    }

    /// A locked space's pane has no doors of its own: the same two ways in it
    /// offers someone who is signed out.
    @ViewBuilder private var signInAgain: some View {
        MacSignInExpiredLine()
        Button("Sign In with Eleven…") { Task { await model.signIn(into: app) } }
            .buttonStyle(MacDoorButtonStyle(prominent: true))
            .disabled(model.phase.busy)
        Button("Use your browser to sign in") { model.signInViaBrowser() }
            .buttonStyle(.link)
            .disabled(model.phase.busy)
    }

    private var panel: some View {
        ApprovalRequestPanel(model: requester, deviceNoun: "Mac",
                             primaryStyle: MacDoorButtonStyle(prominent: true),
                             secondaryStyle: MacDoorButtonStyle(prominent: false))
    }

    private func deviceButton(prominent: Bool) -> some View {
        Button {
            model.askForApproval(into: app)
        } label: {
            HStack(spacing: 6) {
                if requester.starting {
                    ProgressView().controlSize(.small).tint(prominent ? .white : nil)
                } else {
                    Image(systemName: "macbook.and.iphone").accessibilityHidden(true)
                }
                Text(requester.hasAttempted ? HomeApprovalCopy.askAgain : HomeApprovalCopy.startButton)
            }
        }
        .buttonStyle(MacDoorButtonStyle(prominent: prominent))
        .disabled(requester.starting || model.phase.busy)
    }

    private func passkeyButton(prominent: Bool) -> some View {
        Button {
            Task { await model.signIn(into: app) }
        } label: {
            HStack(spacing: 6) {
                if model.phase.busy {
                    ProgressView().controlSize(.small).tint(prominent ? .white : nil)
                } else {
                    Image(systemName: "person.badge.key.fill").accessibilityHidden(true)
                }
                Text("Unlock with your passkey")
            }
        }
        .buttonStyle(MacDoorButtonStyle(prominent: prominent))
        .disabled(model.phase.busy)
    }
}

// 🤖 The Mac's approval inbox: ONE for the whole app (one poll loop),
// polling while this Mac holds an unlocked, saved session.
@MainActor
enum MacApprovals {
    static let inbox: ApprovalInbox = {
        let inbox = ApprovalInbox()
        // 🤖 The Mac has no APNs (no push entitlement, and the relay's topic
        // is the iPhone app's), so it watches for approval requests itself —
        // every 15 s in front, every 60 s behind — and, when Eleven isn't
        // frontmost, says so with a local notification (the same way it
        // banners chat). Same fixed words as the iPhone's push. In front, the
        // approval screen comes up by itself (inbox.showing).
        inbox.onNewRequest = { _ in
            guard !NSApp.isActive else { return }
            let content = UNMutableNotificationContent()
            content.title = HomePush.title
            content.body = HomePush.body
            content.sound = .default
            content.userInfo = ["approval": true]
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "eleven-approval", content: content, trigger: nil))
        }
        return inbox
    }()

    static func refresh() {
        let s = HomeSessionStore.load()
        let unlocked = s?.dek != nil && s?.fresh != true
        inbox.setActive(unlocked, interval: NSApp.isActive ? .seconds(15) : .seconds(60))
    }
}

// 🤖 The approval screen on the Mac: a sheet on the window, raised by itself
// once per new request (and from the rail's menu or the notification).
// Esc / Later only puts it away; saying no is "Not me".
struct MacApproveDeviceSheet: View {
    @ObservedObject var inbox: ApprovalInbox

    var body: some View {
        VStack(spacing: 0) {
            ApprovalScreen(inbox: inbox,
                           primaryStyle: MacDoorButtonStyle(prominent: true),
                           secondaryStyle: MacDoorButtonStyle(prominent: false),
                           onClose: { inbox.close() })
            if inbox.state.isActive {
                Button("Later") { inbox.close() }
                    .buttonStyle(.link)
                    .keyboardShortcut(.cancelAction)
                    .padding(.top, 12)
            }
        }
        .padding(28)
        .frame(width: 400, height: 460)
    }
}
