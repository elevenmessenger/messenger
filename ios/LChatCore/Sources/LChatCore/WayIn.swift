import Foundation

// 🤖 "Make sure you can always get back in", natively: the twin of the web's
// wayin.js. A sign-in keeps the account's first key on one device, so a save
// that adds a space owes the person a key that isn't tied to a device. Here
// that's a phrase; once iCloud Keychain carries the key (DEKSync), an Apple
// sign-in needs no step at all.
//
// It comes after the save: home refuses a phrase on an account's first write,
// and an empty list must never be written (home/phrase.go, provision.go).
// Whether the step shows is read from the saved keys, never from "we showed it
// once"; the owed mark only says when to look, and survives the app closing.
@MainActor
public final class WayIn: ObservableObject {
    public static let shared = WayIn()

    public enum Step: Equatable { case none, ask, skip, sure }
    @Published public private(set) var step: Step = .none
    /// More than one device holds a key: the words say "your devices".
    @Published public private(set) var manyDevices = false
    private var checking = false

    private let owed: () -> Bool
    private let settleMark: () -> Void
    private let look: () async -> Look?

    public init(owed: @escaping () -> Bool = { WayIn.isOwed },
                settle: @escaping () -> Void = { WayIn.settle() },
                look: @escaping () async -> Look? = WayIn.lookAtHome) {
        self.owed = owed
        self.settleMark = settle
        self.look = look
    }

    // ---- the mark ----------------------------------------------------------------

    private nonisolated static var key: String { "lchat.home.wayInOwed" + HomeBase.storageSuffix }
    public nonisolated static let didChange = Notification.Name("lchat.home.wayIn.didChange")
    public nonisolated static var isOwed: Bool { UserDefaults.standard.bool(forKey: key) }

    /// A save just added a space (HomeSync.pushOutcome).
    nonisolated static func owe() {
        UserDefaults.standard.set(true, forKey: key)
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }
    public nonisolated static func settle() { UserDefaults.standard.removeObject(forKey: key) }

    // ---- the decision --------------------------------------------------------------

    /// What home says about the saved list's keys.
    public struct Look: Equatable, Sendable {
        let needed: Bool
        let devices: Int
    }

    nonisolated static func judge(keys: [String: String], anchors: [HomeClient.AnchorEntry]?,
                                  keySyncs: Bool) -> Look {
        let synced = keySyncs && (anchors ?? []).contains { $0.kind == "siwa" }
        let durable = HomeDeviceKey.hasWayInBeyondDevices(keys, livePasskeys: HomeSync.livePasskeys(anchors))
        return Look(needed: !keys.isEmpty && !synced && !durable, devices: HomeDeviceKey.deviceWrapCount(keys))
    }

    /// nil: not signed in and unlocked, nothing saved yet, or home can't be
    /// reached. The mark stays, and the next look decides.
    public nonisolated static func lookAtHome() async -> Look? {
        guard let session = HomeSessionStore.load(), session.dek != nil, session.fresh != true,
              let fetch = try? await HomeClient().fetchBlob(token: session.token),
              let keys = try? HomeCrypto.unpack(fetch.bytes).keys,
              let anchors = try? await HomeClient().anchors(token: session.token) else { return nil }
        return judge(keys: keys, anchors: anchors, keySyncs: DEKSync.enabled)
    }

    /// Show the step if a save owes it and the saved list still needs it.
    public func check() async {
        guard owed(), step == .none, !checking else { return }
        checking = true
        defer { checking = false }
        guard let seen = await look() else { return }
        guard seen.needed else { settleMark(); return }
        manyDevices = seen.devices > 1
        step = .ask
    }

    // ---- the person's choices ------------------------------------------------------

    public func back() { step = .ask }
    public func skip() { step = .skip }
    public func skipAnyway() { step = .sure }
    /// Past both warnings, or a phrase was saved.
    public func finish() {
        settleMark()
        step = .none
    }

    /// Signed out (here, or removed from another device): nothing left to ask.
    public func sessionChanged(signedIn: Bool = HomeSessionStore.load() != nil) {
        if !signedIn { step = .none }
    }

    func words(_ id: String, device: String) -> String {
        LockoutCopy.t(manyDevices ? id + ".devices" : id, ["device": device])
    }
}
