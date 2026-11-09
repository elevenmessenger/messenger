import Foundation
import UserNotifications

// 🤖 Asking for notifications at the right moment (onboarding review P1-26 /
// P1-36, mockup flow 5). The apps used to fire the system permission prompt
// at launch, on a restore, or the moment a space opened — over an empty
// sign-in screen or on top of Eleven's welcome, before the person had any
// reason to say yes. A "Don't Allow" there is permanent.
//
// Now nothing asks on its own. The first time someone SENDS a message, an
// inline line above the composer offers "Get a heads-up when Priya
// replies?" — the moment the value is obvious — and only its "Turn on" tap
// raises the system prompt. "Not now" snoozes the offer. Apps that already
// have permission just keep registering, silently.
//
// Shared by iOS and the Mac; the pure parts (shouldOffer, prompt) are
// unit-tested in NotifyNudgeTests.
public enum NotifyNudge {
    public enum Permission: Equatable { case notAsked, allowed, denied }

    static let snoozeKey = "lchat.notifyNudge.snoozeUntil"
    /// How long "Not now" holds the offer back.
    public static let snoozeDays = 14

    /// Offer only when nobody has asked yet and it isn't snoozed. Once the
    /// system has an answer, it's the system's to change (Settings).
    public static func shouldOffer(_ permission: Permission, now: Date = Date(),
                                   snoozedUntil: Date?) -> Bool {
        guard permission == .notAsked else { return false }
        if let until = snoozedUntil, until > now { return false }
        return true
    }

    /// The line itself. A one-to-one chat names the person you're waiting
    /// on; anywhere else it's "someone".
    public static func prompt(isDirect: Bool, otherName: String) -> String {
        let name = otherName.trimmingCharacters(in: .whitespacesAndNewlines)
        if isDirect, !name.isEmpty { return "Get a heads-up when \(name) replies?" }
        return "Get a heads-up when someone replies?"
    }

    /// The Mac's wording: offered at the top of a space's chat list rather
    /// than after a send, so there's no "reply" yet to point at.
    public static let spacePrompt = "Get a heads-up when someone messages you?"

    public static let turnOn = "Turn on"
    public static let notNow = "Not now"

    // ---- the live bits (system + defaults) ---------------------------------

    public static func permission() async -> Permission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .denied
        default: return .allowed // authorized, provisional, ephemeral
        }
    }

    public static var snoozedUntil: Date? {
        let t = UserDefaults.standard.double(forKey: snoozeKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    public static func snooze(now: Date = Date()) {
        let until = now.addingTimeInterval(Double(snoozeDays) * 24 * 60 * 60)
        UserDefaults.standard.set(until.timeIntervalSince1970, forKey: snoozeKey)
    }

    /// Should the composer show the offer right now?
    public static func offerNow() async -> Bool {
        shouldOffer(await permission(), snoozedUntil: snoozedUntil)
    }

    /// The "Turn on" tap: the ONE place the system prompt is raised. True
    /// when granted (the caller then registers for remote pushes on iOS).
    public static func request() async -> Bool {
        (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }
}
