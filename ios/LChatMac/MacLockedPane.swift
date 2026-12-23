import LChatCore
import SwiftUI

/// A rail entry with no native identity: signing in again pulls the key
/// from the member's Eleven account; there is deliberately no web fallback.
/// Sign-in leads, but it is never the only rung — a one-rung ladder reads
/// as "the app is broken", so the pane always offers the add-device link
/// and re-invite paths too, and every failure leaves them in reach
/// (accounts-and-recovery.md, phase 0). Removal stays as the destructive
/// escape hatch.
struct MacLockedPane: View {
    @EnvironmentObject var app: MacAppState
    let chat: SavedChat
    @ObservedObject var signIn: MacHomeSignIn
    @ObservedObject private var recheck = SealedRecheck.shared

    var body: some View {
        // 🤖 Signed in, but the saved spaces (this one's key among them) are
        // locked on this Mac: the locked screen, whose sheet has the rest.
        if signIn.sessionSealed, recheck.state != .expired {
            MacUnlockDoors(model: signIn, fills: true).padding(.bottom, 40)
        } else {
            missingKey
        }
    }

    private var missingKey: some View {
        ContentUnavailableView {
            Label(app.serverName(chat), systemImage: "lock")
        } description: {
            Text("This space can't be unlocked on this Mac yet. Sign in with Eleven to bring its key back, link it from another device, or ask a member for a fresh invite.")
        } actions: {
            if signIn.sessionSealed {
                MacSignInAgain(model: signIn).frame(maxWidth: 320)
            } else if signIn.phase.busy {
                ProgressView().controlSize(.small)
            } else {
                Button("Sign In with Eleven…") {
                    Task { await signIn.signIn(into: app) }
                }
                .buttonStyle(.borderedProminent)
            }
            Button("Link from Your iPhone…") {
                app.requestAddFromLink(hint: "On your iPhone (or anywhere you're already in this space), open the space menu, choose Add a device, and bring the link here — it signs this Mac in as you, with your history.")
            }
            Button("Ask for a New Invite…") {
                app.requestAddFromLink(hint: "Any member of this space can send you a fresh invite link — add it here. You'll rejoin as a new member.")
            }
            Button("Remove from This Mac", role: .destructive) { app.remove(chat) }
            if case .failed(let msg) = signIn.phase {
                Text(msg).font(.footnote).foregroundStyle(.red)
                    .frame(maxWidth: 420)
            } else if signIn.phase.signedIn {
                // Signed in, yet this pane still renders: the account didn't
                // hold a key for this space — say so instead of dead-ending.
                Text("You're signed in, but that account doesn't hold a key for this space. Link it from a device that's already in, or ask a member for a fresh invite.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: 420)
            }
        }
    }
}
