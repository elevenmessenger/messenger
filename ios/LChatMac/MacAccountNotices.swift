import LChatCore
import SwiftUI

// 🤖 What the Mac says about the Eleven account above the chat pane: inline,
// taking layout space, one at a time.
struct MacAccountNotices: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var signIn: MacHomeSignIn
    // Whether this Mac's spaces reached the Eleven account (MacSaveLine).
    @ObservedObject private var save = HomeSaveStatus.shared
    @AppStorage(LockedOut.approverSnoozeKey) private var approverSnoozed = false
    @State private var signingIn = false

    var body: some View {
        if signIn.removedNotice && !signIn.sessionExists {
            // Removed in "Your devices" elsewhere: signed out of Eleven,
            // spaces kept, until the next sign-in (or "Got it").
            notice {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(HomeRemoval.notice(deviceNoun: "Mac"))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Got it") { HomeRemoval.clearNotice() }
                }
            }
        } else if signIn.sessionExists, save.state.isBehind, !app.chats.isEmpty, !signingIn {
            // A save to the account that didn't land: a standing line until a
            // later save does.
            notice { MacSaveLine(sealed: signIn.sessionSealed) }
        } else if signingIn || LockedOut.approverCardDue(hasSpaces: !app.instances.isEmpty,
                                                         signedIn: signIn.sessionExists, snoozed: approverSnoozed) {
            // Spaces here but no Eleven account: it can't let a new device in.
            // It stays while its sheet is up, or the sheet would go with it.
            notice { ApproverCard(deviceNoun: "Mac") { signingIn = true } }
                .sheet(isPresented: $signingIn) { MacSignInSheet(model: signIn) }
        }
    }

    @ViewBuilder private func notice(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .frame(maxWidth: 560)
            .padding(.horizontal, 16)
            .padding(.top, 30) // clears the hidden title bar's traffic lights
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
        Divider()
    }
}

/// The sign-in doors in a sheet, for a Mac that already has spaces. Closes
/// once signed in; if the account's list is locked here, it carries on to
/// unlocking it.
struct MacSignInSheet: View {
    @ObservedObject var model: MacHomeSignIn
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Text(LockoutCopy.t("approver.go"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if case .failed(let msg) = model.phase {
                Text(msg).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            MacSignInDoors(model: model)
            Button("Close") {
                model.approval.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(28)
        .frame(width: 400)
        .frame(minHeight: 260)
        .onChange(of: model.sessionExists && !model.sessionSealed) { _, open in if open { dismiss() } }
    }
}

/// "No other device to hand?" (LChatCore LockedOutView), over the unlock
/// doors. It goes when they do: starting fresh unlocks this Mac.
struct MacLockedOutSheet: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    /// What each way in does; the host runs it once this sheet has gone.
    let usePasskey: () -> Void
    let usePhrase: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            LockedOutView(doors: model.phraseDoors, requester: model.approval,
                          instances: { app.instancesInRailOrder() },
                          primaryStyle: MacDoorButtonStyle(prominent: true),
                          secondaryStyle: MacDoorButtonStyle(prominent: false),
                          usePasskey: { pick(usePasskey) }, usePhrase: { pick(usePhrase) })
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(28)
        .frame(width: 460)
    }

    private func pick(_ way: () -> Void) {
        model.approval.cancel()
        way()
        dismiss()
    }
}
