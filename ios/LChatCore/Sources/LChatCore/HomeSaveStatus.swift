import Combine
import Foundation
import SwiftUI

// 🤖 Whether this device's spaces actually reached the member's Eleven
// account. HomeSync.pushSoon used to swallow every failure — offline, a
// refused write, a session that can't open the saved list — so a member
// could join a space, see it right there, and never learn it hadn't been
// saved to their account (part of the join-loss report: the space then
// "vanished" on the next device). Now every queued push reports how it
// ended, and both apps show a persistent inline line until a later push
// lands: "Not saved to your Eleven account yet" + Retry, or "Unlock your
// spaces to save this one" when the session is locked on this device.
//
// The state-transition rule is pure (HomeSaveState.after) so it's tested;
// HomeSaveStatus is the one observable copy the UI watches.

/// How one push attempt ended (HomeSync.pushOutcome).
public enum HomePushOutcome: Equatable {
    /// The write landed — the account holds this device's list.
    case landed
    /// Nothing needed writing (a brand-new account with no spaces yet).
    case nothingToWrite
    /// Signed in, but this device holds no key for the saved list (an
    /// Apple/email sign-in still locked, or a fresh key another device beat).
    case locked
    /// The write didn't land: offline, refused, or the race retries ran out.
    case failed
    /// Not signed in (or this device was removed) — nothing to save to.
    case signedOut
}

public enum HomeSaveState: Equatable {
    case idle
    case saving
    /// A write didn't land; the member can retry.
    case failed
    /// Signed in, but the saved list is locked on this device.
    case needsUnlock

    /// The state a finished push leaves behind. A landed write — or nothing
    /// to write — clears any earlier failure; signed out has no account to
    /// fall behind.
    public static func after(_ outcome: HomePushOutcome) -> HomeSaveState {
        switch outcome {
        case .landed, .nothingToWrite, .signedOut: return .idle
        case .locked: return .needsUnlock
        case .failed: return .failed
        }
    }

    /// Whether this state means the device holds changes the account
    /// doesn't — persisted, so the line (and a retry) survive a relaunch.
    public var isBehind: Bool { self == .failed || self == .needsUnlock }

    /// What a relaunch starts from: still behind if the last push was, read
    /// against today's session (it may have been unlocked meanwhile).
    public static func atLaunch(wasBehind: Bool, sessionExists: Bool, sessionLocked: Bool) -> HomeSaveState {
        guard wasBehind, sessionExists else { return .idle }
        return sessionLocked ? .needsUnlock : .failed
    }
}

/// The observable save state both apps' inline lines watch. Main-actor:
/// it's UI state; HomeSync hops here to report.
@MainActor
public final class HomeSaveStatus: ObservableObject {
    public static let shared = HomeSaveStatus()

    /// UserDefaults is fine here: a yes/no "the account is behind" flag,
    /// no secret and no content.
    static let behindKey = "home_save_behind"

    @Published public private(set) var state: HomeSaveState
    private var sessionWatch: AnyCancellable?
    private let defaults: UserDefaults
    private let session: () -> HomeSession?
    private let announce: (String) -> Void

    /// The seams (defaults, session, announcer) are for tests; the apps use
    /// `shared`, which reads the real Keychain session and speaks through
    /// VoiceOver.
    init(defaults: UserDefaults = .standard,
         session: @escaping () -> HomeSession? = HomeSessionStore.load,
         announce: @escaping (String) -> Void = HomeSaveStatus.voiceOver) {
        self.defaults = defaults
        self.session = session
        self.announce = announce
        let current = session()
        state = HomeSaveState.atLaunch(wasBehind: defaults.bool(forKey: Self.behindKey),
                                       sessionExists: current != nil,
                                       sessionLocked: current?.dek == nil)
        // Signing out (or being removed) ends "behind": there's no account
        // to be behind any more.
        sessionWatch = NotificationCenter.default.publisher(for: HomeSessionStore.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self, self.session() == nil { self.set(.idle) }
                }
            }
    }

    /// Whether a relaunch should retry the push straight away.
    public var shouldRetryAtLaunch: Bool { state == .failed }

    func noteSaving() {
        // Keep a standing "needs unlock" through a push that will only
        // land on it again — no flicker to "saving" and back. Once the
        // session holds a key (just unlocked), this push is the real one.
        if state == .needsUnlock, session()?.dek == nil { return }
        set(.saving)
    }

    func note(_ outcome: HomePushOutcome) {
        set(HomeSaveState.after(outcome))
    }

    private func set(_ s: HomeSaveState) {
        let wasBehind = state.isBehind
        if state != s { state = s }
        // A save in flight counts as behind ON DISK until it lands: if the
        // app is killed mid-push, the relaunch must come back showing the
        // line and retrying, not quietly idle. Only a signed-in save does —
        // with no session there's no account to be behind.
        let behind = s == .saving ? session() != nil : s.isBehind
        defaults.set(behind, forKey: Self.behindKey)
        // The line appearing is news: say it to VoiceOver once, as it
        // appears (not on every repeat of the same state).
        if s.isBehind, !wasBehind, session() != nil {
            announce(s == .needsUnlock ? HomeSaveCopy.needsUnlock : HomeSaveCopy.notSaved)
        }
    }

    /// The apps' announcer: VoiceOver (iOS and macOS alike, via SwiftUI).
    public static func voiceOver(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}

/// The inline lines' words, shared so iOS and the Mac can't drift. No
/// "backup", no "passkey" — the member's Eleven account and unlocking.
public enum HomeSaveCopy {
    public static let notSaved = "Not saved to your Eleven account yet"
    public static let retry = "Retry"
    public static let retryLabel = "Retry saving your spaces to your Eleven account"
    public static let needsUnlock = "Unlock your spaces to save this one"
    public static let unlock = "Unlock"
    public static let saving = "Saving your spaces…"
}
