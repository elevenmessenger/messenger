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

/// The sealed ways in, wherever a locked Mac offers them (first-run card,
/// Settings, a locked space's pane). While a request is live the exchange has
/// the space to itself.
struct MacUnlockDoors: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @ObservedObject var requester: ApprovalRequester
    @State private var showOthers = false

    private var passkeyLeads: Bool { model.sealedPasskey }
    /// Offer the passkey unless the vault is known to hold no passkey wrap.
    private var offersPasskey: Bool { !model.sealedOptionsKnown || model.sealedPasskey }

    var body: some View {
        VStack(spacing: 10) {
            if requester.state.isLive {
                panel
            } else {
                if passkeyLeads { passkeyButton(prominent: true) } else { deviceButton(prominent: true) }
                panel // the last attempt's closing line, if any
                if showOthers {
                    if passkeyLeads { deviceButton(prominent: false) }
                    MacSealedPhraseDoor(model: model) // only when the account has one
                    if !passkeyLeads && offersPasskey { passkeyButton(prominent: false) }
                } else if passkeyLeads || model.sealedPhrase || offersPasskey {
                    Button(HomeApprovalCopy.otherWays) { showOthers = true }
                        .buttonStyle(.link)
                }
            }
        }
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
