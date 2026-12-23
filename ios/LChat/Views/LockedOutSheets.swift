import LChatCore
import SwiftUI

// 🤖 iOS hosts for LChatCore's ApproverCard and the sign-in it asks for
// (mockup 08).

/// The sign-in doors in a sheet of their own, for a phone that already has
/// spaces. Closes once signed in; if the account's list is locked here, the
/// same sheet carries on to unlocking it.
struct SignInSheet: View {
    @ObservedObject var model: HomeSignInModel
    @ObservedObject private var recheck = SealedRecheck.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if case .failed(let msg) = model.phase, !model.sessionSealed || recheck.state == .expired {
                        Label(msg, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    SignInDoors(model: model, offersSwitchAccount: false)
                }
                .padding(.top, 16)
            }
            .navigationTitle(LockoutCopy.t("approver.go"))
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
        .onChange(of: model.sessionExists && !model.sessionSealed) { _, open in if open { dismiss() } }
    }
}

/// The spaces home's section for ApproverCard.
struct ApproverSection: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    @AppStorage(LockedOut.approverSnoozeKey) private var snoozed = false
    @State private var signingIn = false

    var body: some View {
        // While the sheet is up the section stays, or the sheet would go with
        // it the moment a sign-in lands locked.
        if signingIn || LockedOut.approverCardDue(hasSpaces: !app.instances.isEmpty, signedIn: model.sessionExists,
                                                  snoozed: snoozed) {
            Section { ApproverCard { signingIn = true } }
                .sheet(isPresented: $signingIn) { SignInSheet(model: model) }
        }
    }
}
