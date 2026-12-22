import Foundation

// 🤖 Sign-out wipes this device (keys, spaces, drafts), on the promise that
// signing back in brings everything back — which is only true if the
// account actually holds this device's spaces. The last save before the
// wipe can fail (offline), find the account's list locked on this device
// (signed in with Apple or email, not approved yet), or be refused. Then a
// space joined here and never saved would be gone for good while the
// dialog said "sign back in to get them back" (onboarding review P0-4).
//
// So the apps save first and wipe only when the save landed; otherwise they
// say plainly what would be lost and let the member retry or choose to lose
// it. Shared by iOS (LChatApp) and the Mac (MacHomeSignIn).
public enum SignOutGuard {
    /// Whether the wipe can go ahead after the last save ended in `outcome`.
    /// A device with no spaces has nothing to lose either way.
    public static func safeToWipe(after outcome: HomePushOutcome, hasSpaces: Bool) -> Bool {
        guard hasSpaces else { return true }
        switch outcome {
        case .landed, .nothingToWrite: return true
        case .locked, .failed, .signedOut: return false
        }
    }

    /// 🤖 The first question, shared by iPhone, iPad and the Mac: what this
    /// sign-out would leave behind (HomeSync.signOutRisk).
    public static func confirmTitle(risk: HomeSync.SignOutRisk, device: String) -> String {
        switch risk {
        case .onlyThisDevice:
            return "This \(device) is the only way into your saved spaces. If you sign out, they can't be brought back. To keep them, sign in on another device and allow it from here first."
        case .onlyDevices:
            return "Only your devices can open your saved spaces, and a device can lose its key without warning. Make a phrase in Ways to unlock before you sign out."
        case .none:
            return "Sign out? Your spaces, messages and keys are removed from this \(device). Sign back in to get them back."
        }
    }

    public static let unsavedTitle = "Your spaces aren't saved to your account yet"

    /// Why, in the member's words, and what signing out now would cost.
    public static func unsavedMessage(after outcome: HomePushOutcome, device: String) -> String {
        let why: String
        switch outcome {
        case .locked:
            why = "Your saved spaces are still locked on this \(device), so the ones here couldn't be added to your account."
        default:
            why = "Eleven couldn't save them just now. You may be offline."
        }
        return why + " If you sign out, the spaces on this \(device) are removed and can't be brought back by signing in."
    }

    public static let tryAgain = "Try again"
    public static let signOutAnyway = "Sign out anyway"
}
