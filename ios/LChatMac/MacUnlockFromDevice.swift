import AppKit
import LChatCore
import SwiftUI
import UserNotifications

// 🤖 Unlocking saved spaces on this Mac, and allowing another device to do
// the same — iOS's UnlockFromDevice.swift in the Mac idiom. The design is the
// signed-off flow 7 mockup (2026-12-07) with mockup 11's locked screen: one
// message, one button picked by what the account has, one quiet link to the
// rest, and approving on a screen of its own, never inline above the chat.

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

extension MacHomeSignIn {
    /// 🤖 iOS's passkeyDidntOpen: signed in is still signed in, so land it on
    /// this Mac's own key if it has one, else on the locked screen. A key that
    /// answered differently here is, in practice, 1Password's Mac app, and its
    /// browser extension often does open the list, so the browser still opens
    /// by itself, now over a screen that has the other ways in if it doesn't.
    @available(macOS 15.0, *)
    func passkeyDidntOpen(_ opening: PasskeyOpening, _ result: HomeAuth.Result, into app: MacAppState) async -> Phase {
        var landed = Phase.sealed
        if case .wrongKey = opening { LockedOut.notePasskeyTried(result.credentialID, .wrongKey) } else {
            LockedOut.notePasskeyTried(result.credentialID, .noKey)
        }
        if LockedOut.signsIn(over: HomeSessionStore.load(), expired: SealedRecheck.shared.state == .expired) {
            landed = await finishAnchor(HomeClient.AnchorFinish(token: result.token, proof: result.proof, created: false),
                                        method: .passkey, into: app)
        } else {
            readWays() // the button may change
            if case .noKey = opening { return .failed(LockoutCopy.t("locked.why.noKey")) }
        }
        guard case .wrongKey = opening, landed == .sealed else { return landed }
        signInViaBrowser()
        return .browser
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
            .font(.callout).foregroundStyle(ReadableColor.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The locked screen (LChatCore UnlockScreen) with this app's acts behind it:
/// the first-run window, a locked space's pane and Settings all show this one.
struct MacUnlockDoors: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    /// A pane of its own, with the mark; otherwise it sits in a form or sheet.
    var fills = false
    /// Off where dropping the session would strand what's on screen.
    var offersSwitchAccount = true

    var body: some View {
        UnlockScreen(host: host, requester: model.approval, mark: fills ? Image("ElevenMark") : nil, fills: fills,
                     primaryStyle: MacDoorButtonStyle(prominent: true),
                     secondaryStyle: MacDoorButtonStyle(prominent: false))
    }

    private var host: UnlockHost {
        var h = UnlockHost(look: model.sealedLook, doors: model.phraseDoors,
                           instances: { app.instancesInRailOrder() },
                           recheck: { await SealedRecheck.shared.run(into: app) }, readWays: model.readWays,
                           askAnotherDevice: { model.askForApproval(into: app) },
                           usePasskey: { Task { await model.signIn(into: app) } },
                           usePhrase: { try await model.unlockWithPhrase($0, into: app) })
        h.busy = model.phase.busy
        h.opening = model.phase == .syncing
        switch model.phase {
        case .failed(let msg): h.status = msg
        case .browser: h.status = LockoutCopy.t("mac.browser")
        default: break
        }
        if offersSwitchAccount {
            h.addFromLink = { app.requestAddFromLink() }
            h.switchAccount = { model.switchAccount() }
        }
        return h
    }
}

/// Home ended this Mac's sign-in: say so, one door, and the other doors (and a
/// link) in one sheet. iOS's SignedOutScreen.
struct MacSignedOutScreen: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @State private var othersOpen = false
    @State private var addLink = false

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image("ElevenMark").resizable()
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            line.frame(maxWidth: 420)
            Spacer()
            MacSignInDoors(model: model, shown: .lead(others: { othersOpen = true }))
        }
        .padding(.bottom, 40)
        .readableColors()
        .sheet(isPresented: $othersOpen, onDismiss: {
            if addLink { app.requestAddFromLink() }
            addLink = false
        }) {
            VStack(spacing: 14) {
                Text("Other ways to sign in").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if case .failed = model.phase { line }
                MacSignInDoors(model: model, shown: .rest)
                Button(AddFromLinkCopy.addFromLinkTitle) {
                    addLink = true
                    othersOpen = false
                }
                .buttonStyle(.link)
                Button("Close") { othersOpen = false }.keyboardShortcut(.cancelAction)
            }
            .padding(28)
            .frame(width: 400)
            .readableColors()
        }
    }

    private var line: some View {
        let text = switch model.phase {
        case .failed(let msg): msg
        case .browser: LockoutCopy.t("mac.browser")
        default: SealedRecheck.expiredLine(deviceNoun: "Mac")
        }
        return Text(text).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }
}

/// A locked space's pane has no doors of its own: the same two ways in it
/// offers someone who is signed out.
struct MacSignInAgain: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn

    var body: some View {
        VStack(spacing: 10) {
            MacSignInExpiredLine()
            Button("Sign In with Eleven…") { Task { await model.signIn(into: app) } }
                .buttonStyle(MacDoorButtonStyle(prominent: true))
            Button("Use your browser to sign in") { model.signInViaBrowser() }.buttonStyle(.link)
        }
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
        // approval window comes up by itself (MacApprovalWindow).
        inbox.raisesItself = { NSApp.isActive }
        inbox.onNewRequest = { _ in
            guard !NSApp.isActive else { return }
            MacApprovalWindow.shared.cameWhileAway()
            let content = UNMutableNotificationContent()
            content.title = HomePush.title
            content.body = HomePush.body
            content.sound = .default
            content.userInfo = ["approval": true]
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "eleven-approval", content: content, trigger: nil))
        }
        MacApprovalWindow.shared.watch(inbox)
        return inbox
    }()

    static func refresh() {
        let s = HomeSessionStore.load()
        let unlocked = s?.dek != nil && s?.fresh != true
        inbox.setActive(unlocked, interval: NSApp.isActive ? .seconds(15) : .seconds(60))
        if NSApp.isActive { MacApprovalWindow.shared.cameBack() }
    }
}
