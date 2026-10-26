import Foundation

// 🤖 Approval pushes for the iPhone app (home/approvalpush.go;
// docs/accounts-and-recovery.md § Approval pushes): an unlocked app gives
// home its APNs device token, so when a new device asks to open your spaces
// home can have the central relay show "Approve a new device?" here instead
// of waiting for you to open Eleven. The banner's words are the relay's,
// fixed and generic; tapping it brings the app forward, where the approval
// inbox shows the request inline.
//
// What home learns: this device's APNs token, filed under the account (new
// metadata, documented). It's the same token every space you're in already
// holds; it opens nothing.
public enum HomePush {
    /// The approval banner's words — the relay's fixed copy
    /// (internal/apns ApprovalTitle/ApprovalBody), reused by the Mac's local
    /// notification so every surface says the same thing.
    public static let title = "Approve a new device?"
    public static let body = "A device is asking to open your spaces. Only approve it if you’re signing in there right now."

    /// Re-register at most this often (home expires registrations it hasn't
    /// heard from in a while).
    static let refreshInterval: TimeInterval = 24 * 60 * 60

    static var lastKey: String { "lchat.home.push.registered" + HomeBase.storageSuffix }

    /// What was last registered, and when — "<session token suffix>|<apns>"
    /// plus a timestamp; a different sign-in or a new APNs token registers
    /// straight away.
    static func marker(sessionToken: String, apnsHex: String) -> String {
        String(sessionToken.suffix(8)) + "|" + apnsHex
    }

    static func needsRegister(last: [String: Any]?, marker: String, now: Date) -> Bool {
        guard let last, (last["m"] as? String) == marker,
              let at = (last["at"] as? NSNumber)?.doubleValue else { return true }
        return now.timeIntervalSince1970 - at >= refreshInterval
    }

    /// Register this device's APNs token for approval pushes — only with an
    /// unlocked, saved session (only such a device can approve). Quiet, best
    /// effort, at most daily.
    public static func registerIfReady(apnsHex: String?, sandbox: Bool,
                                       client: HomeClient = HomeClient()) async {
        guard let apnsHex, !apnsHex.isEmpty, let session = HomeSessionStore.load(),
              session.dek != nil, session.fresh != true else { return }
        let m = marker(sessionToken: session.token, apnsHex: apnsHex)
        let last = UserDefaults.standard.dictionary(forKey: lastKey)
        guard needsRegister(last: last, marker: m, now: Date()) else { return }
        if await client.registerPush(token: session.token, apnsHex: apnsHex, sandbox: sandbox) {
            UserDefaults.standard.set(["m": m, "at": Date().timeIntervalSince1970], forKey: lastKey)
        }
    }

    /// Stop approval pushes here — sign-out, before the session is wiped.
    public static func unregister(client: HomeClient = HomeClient()) async {
        UserDefaults.standard.removeObject(forKey: lastKey)
        guard let session = HomeSessionStore.load() else { return }
        await client.unregisterPush(token: session.token)
    }

    /// Forget the local marker (a removal: home already dropped the
    /// registration with the revoked session).
    public static func forget() {
        UserDefaults.standard.removeObject(forKey: lastKey)
    }
}
