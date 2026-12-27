import LChatCore
import SwiftUI

// 🤖 The second question when the save before sign-out didn't land: retry,
// lose the unsaved spaces, or cancel. And the one for when the account has a
// different key to a space (KeysLost). Attached wherever Sign Out… lives.
struct MacUnsavedSignOut: ViewModifier {
    @ObservedObject var model: MacHomeSignIn
    let app: MacAppState

    func body(content: Content) -> some View {
        content.confirmationDialog(
            SignOutGuard.unsavedTitle,
            isPresented: Binding(get: { model.unsavedSignOut != nil },
                                 set: { if !$0 { model.unsavedSignOut = nil } }),
            titleVisibility: .visible
        ) {
            Button(SignOutGuard.tryAgain) { Task { await model.signOut(from: app) } }
            Button(SignOutGuard.signOutAnyway, role: .destructive) {
                Task { await model.signOut(from: app, force: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SignOutGuard.unsavedMessage(after: model.unsavedSignOut ?? .failed, device: "Mac"))
        }
        .keysLostQuestion($model.keysLost, device: "Mac") {
            Task { await model.signOut(from: app, losingKeys: true) }
        }
    }
}

extension MacHomeSignIn {
    /// Asks about the keys instead of the usual question, unless this Mac being
    /// the only way in comes first. Then the keys are asked about after the save.
    func asksAboutKeys(_ risk: HomeSync.SignOutRisk, _ app: MacAppState) -> Bool {
        keysLost = risk == .none ? KeysLost(app.instancesInRailOrder()) : nil
        return keysLost != nil
    }
}
