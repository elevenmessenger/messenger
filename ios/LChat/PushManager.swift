import SwiftUI
import UserNotifications

// APNs plumbing for the shell. The server relays only ciphertext (see apns.go);
// the notification extension (LChatNSE) decrypts locally, so this file is just
// registration + routing:
//   - ask permission and register once the user has a chat
//   - post the APNs token to EVERY joined instance (each server pushes its own)
//   - suppress banners for the chat that's open on-screen
//   - tapping a notification deep-links to its chat
//
// Note: receiving real pushes needs the aps-environment entitlement (paid team,
// see ios/README.md go-live notes); registration silently no-ops without it.
final class PushManager: NSObject, ObservableObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let openThread = Notification.Name("lchat.openThread")
    private static let tokenKey = "lchat.apnsToken" // last token, for re-subscribing new instances

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// Ask for permission (first time) and (re)register. Call whenever the app
    /// has at least one instance — repeat calls are cheap and idempotent.
    func enablePush() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(hex, forKey: Self.tokenKey)
        subscribeAll(apnsToken: hex)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Silent on dev builds without the push entitlement; real failures are
        // visible as a missing /api/apns/subscribe in the server's router log.
    }

    /// Push the stored APNs token to an instance that was just added (the
    /// registration callback only fires once per token).
    func subscribeNewInstance(_ inst: SavedInstance) {
        guard let hex = UserDefaults.standard.string(forKey: Self.tokenKey) else { return }
        subscribe(inst, apnsToken: hex)
    }

    private func subscribeAll(apnsToken: String) {
        for inst in InstancesStore.load() { subscribe(inst, apnsToken: apnsToken) }
    }

    private func subscribe(_ inst: SavedInstance, apnsToken: String) {
        guard let base = inst.baseURL else { return }
        #if DEBUG
        let sandbox = true // Xcode/dev builds get APNs sandbox tokens
        #else
        let sandbox = false
        #endif
        var req = URLRequest(url: base.appendingPathComponent("api/apns/subscribe"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "token": inst.deviceToken, "apns_token": apnsToken, "sandbox": sandbox,
        ])
        URLSession.shared.dataTask(with: req).resume() // best-effort
    }

    // MARK: Presentation + taps

    // Which chat is on-screen right now (set by the pushed ChatView) — a banner
    // for the conversation you're reading is just noise.
    static var activeThreadID: String?

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let thread = notification.request.content.userInfo["thread"] as? String
        if let thread, thread == Self.activeThreadID,
           UIApplication.shared.applicationState == .active {
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let thread = response.notification.request.content.userInfo["thread"] as? String {
            NotificationCenter.default.post(name: Self.openThread, object: thread)
        }
        completionHandler()
    }
}
