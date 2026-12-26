#if DEBUG
import LChatCore
import UIKit

// 🤖 What LChatUITests can put in the app through its launch environment: a
// sign-in with no key, straight onto the locked screen (LockedScreenUITests),
// or with a made-up one, to approve another device (ApprovalSheetUITests), fix a
// saved key (KeyFixUITests) or sign out (SignOutUITests), and the spaces on this
// phone. Or signed out, about to use a made-up saved key (HomeAuth.testAnswer).
// Never against the real home.
enum TestDoors {
    static func open() {
        let env = ProcessInfo.processInfo.environment
        // A UI test can't turn the simulator dark from inside (it hangs).
        // Admin's tests (AdminUITests) ask for it with no sign-in.
        if env["LCHAT_TEST_DARK"] != nil {
            NotificationCenter.default.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main) { n in
                MainActor.assumeIsolated { (n.object as? UIWindow)?.overrideUserInterfaceStyle = .dark }
            }
        }
        let token = env["LCHAT_TEST_HOME_TOKEN"] ?? ""
        guard HomeBase.url != HomeBase.production, !token.isEmpty || env["LCHAT_TEST_PASSKEY"] != nil else { return }
        let key = env["LCHAT_TEST_HOME_KEY"].flatMap { Data(base64urlEncoded: $0) }
        if token.isEmpty {
            HomeSessionStore.clear()
        } else {
            HomeSessionStore.save(key.map { HomeSession(token: token, credentialID: "x", dek: .init(data: $0)) } ?? HomeSession(token: token))
        }
        UserDefaults.standard.removeObject(forKey: HomeSignInModel.lastSignInKey) // an earlier test's
        WayIn.settle() // an earlier test's too: it would cover the screen
        // The spaces, as [SavedInstance], and nothing remembered about their keys.
        let spaces = env["LCHAT_TEST_SPACES"].flatMap { try? JSONDecoder().decode([SavedInstance].self, from: Data($0.utf8)) }
        InstancesStore.save(spaces ?? [])
        SpaceKeys.update { $0 = SpaceKeys() }
    }
}
#endif
