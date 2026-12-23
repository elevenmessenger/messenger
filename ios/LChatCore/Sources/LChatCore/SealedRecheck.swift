import Combine
import Foundation

// 🤖 "Your spaces are locked" has to be true before a screen says it. A
// session with no key LOOKS locked, but it can also mean nobody has looked:
//
// - the look at sign-in failed (HomeSync.landAnchor couldn't reach home), or
// - an app from before device-held keys saved an Apple or email sign-in with
//   no key, on an account that never saved anything.
//
// Neither can be unlocked: no device holds a key to a list that doesn't exist,
// so asking one to approve waits forever. So a keyless session is looked up
// again at launch, when the app comes back after a failed look, and by the
// unlock screen itself. No saved list → this device makes the key, exactly as
// a first sign-in does. A list this device can open → it opens. A list it
// can't → locked, truthfully. Couldn't look → say so and offer to try again.
// Home no longer knows this sign-in (401) → looking again can't help, so the
// sign-in doors come back, and say why.
//
// It never replaces a saved list: the first write is If-Match "0"
// (HomeSync.createFirstVault), so a list saved meanwhile wins and this
// session goes back to locked.
@MainActor
public final class SealedRecheck: ObservableObject {
    /// One for the app: every sign-in surface is showing the same session.
    public static let shared = SealedRecheck()

    public enum State: Equatable {
        case unknown   // nobody has looked since this session was stored
        case checking
        case locked    // a saved list exists and this device can't open it
        case failed    // couldn't look
        case expired   // home answered: this sign-in is over
    }

    @Published public private(set) var state: State = .unknown

    /// The sign-in home turned down; `expired` is only ever about this one.
    private var expiredToken: String?
    private var sessionWatch: AnyCancellable?

    private let load: () -> HomeSession?
    private let save: (HomeSession) -> Void
    private let look: (String) async throws -> HomeSync.AnchorLanding

    public init(load: @escaping () -> HomeSession? = { HomeSessionStore.load() },
                save: @escaping (HomeSession) -> Void = { HomeSessionStore.save($0) },
                look: @escaping (String) async throws -> HomeSync.AnchorLanding = SealedRecheck.lookAtHome) {
        self.load = load
        self.save = save
        self.look = look
        sessionWatch = NotificationCenter.default.publisher(for: HomeSessionStore.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.sessionChanged() } }
    }

    /// Another sign-in, an unlock or a sign-out ends "expired".
    func sessionChanged() {
        guard state == .expired else { return }
        if let now = load(), now.token == expiredToken, now.dek == nil { return }
        state = .unknown
    }

    /// A sign-in just looked for itself (nil = it couldn't): carry its answer,
    /// so the unlock screen doesn't ask again, or says at once that nobody
    /// could look.
    public func landed(_ landing: HomeSync.AnchorLanding?) { state = Self.state(after: landing) }

    /// What a look says about the lock. tokenOnly: nothing is saved, but this
    /// device couldn't keep a key just now. That isn't locked either, so
    /// trying again is the honest offer.
    static func state(after landing: HomeSync.AnchorLanding?) -> State {
        switch landing {
        case .sealed: return .locked
        case .fresh, .unlocked: return .unknown
        case .tokenOnly, nil: return .failed
        }
    }

    /// Worth looking (again): not once home has answered for this sign-in.
    public var isDue: Bool { state != .locked && state != .expired }

    /// Look again if the stored session has no key. Returns the landing when
    /// it turned out not to be locked; the session is already stored, and the
    /// caller brings the spaces in (.unlocked) or saves this device's (.fresh).
    public func run() async -> HomeSync.AnchorLanding? {
        guard state != .checking, let session = load(), session.dek == nil else { return nil }
        state = .checking
        // Its own task: closing the sheet that asked must not turn a look that
        // was going fine into a failed one.
        let result = await Task { [look] in try await look(session.token) }.result
        let landing = try? result.get()
        // Signed out, signed in again or unlocked while we looked: whoever did
        // that knows better than this answer.
        guard let now = load(), now.token == session.token, now.dek == nil else {
            if state == .checking { state = .unknown }
            return nil
        }
        if case .failure(HomeClientError.http(401, _)) = result {
            (expiredToken, state) = (session.token, .expired)
            return nil
        }
        state = Self.state(after: landing)
        guard let landing, landing.session.dek != nil else { return nil }
        save(landing.session)
        return landing
    }

    /// The same look a sign-in takes, given up after 15 seconds: the unlock
    /// screen is waiting on it.
    public nonisolated static func lookAtHome(token: String) async throws -> HomeSync.AnchorLanding {
        try await withThrowingTaskGroup(of: HomeSync.AnchorLanding.self) { group in
            group.addTask { try await HomeSync.landAnchor(token: token, created: false) }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw HomeClientError.network
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw HomeClientError.network }
            return first
        }
    }

    public nonisolated static let checkingLine = "Checking your spaces…"
    public nonisolated static let failedLine = "Eleven couldn't check your spaces just now. You may be offline."
    public nonisolated static let tryAgain = "Try again"
    public static func expiredLine(deviceNoun: String = HomeDeviceKey.deviceNoun) -> String {
        "You’ve been signed out of Eleven on this \(deviceNoun). Sign in again to open your saved spaces."
    }
}
