import Foundation
import Security

// 🤖 The invite link a member is in the middle of using, kept across a
// relaunch. Both apps park an arrived (or pasted) invite on the confirm
// sheet until the member taps through it — and the most common way through
// is "sign in first", which can mean leaving for Mail to fetch a code. iOS
// is free to kill the app meanwhile; with the link held only in memory the
// member came back signed in with the space they were invited to missing
// (the join-loss report). So the pending link is written down the moment it
// arrives and cleared only when it's used up, cancelled, or stale.
//
// The link carries the invite SECRET in its #fragment, so where it's kept
// matters (AGENTS.md, the one rule — the secret lives only in the link and
// in on-device protected storage, never on any server):
//   - the Keychain, never UserDefaults/files — those land in device backups
//     in the clear;
//   - `…WhenUnlockedThisDeviceOnly` — readable only while the device is
//     unlocked (the confirm sheet only ever needs it then), and never
//     migrated to another device through a backup restore;
//   - non-synchronizable — never iCloud Keychain;
//   - this app's OWN access group, not the shared app-family group the
//     identities use: the share extension and notification extension have no
//     business reading an in-flight invite, so it stays out of the group they
//     can see (see KeychainPendingInviteBackend).
// It also expires: an hour is long enough to fetch a sign-in code, short
// enough that a forgotten invite doesn't pop up days later. The saved-at
// time rides beside the link inside the same item.

/// What's written for a pending invite: the link and when it was parked.
public struct PendingInviteRecord: Codable, Equatable {
    public let link: String
    /// Seconds since 1970 — when the link arrived on this device.
    public let savedAt: Double

    public init(link: String, savedAt: Double) {
        self.link = link
        self.savedAt = savedAt
    }
}

/// The storage seam: the Keychain in the apps, an in-memory dictionary in
/// tests. One opaque blob per account name.
public protocol PendingInviteBackend: AnyObject {
    func read(account: String) -> Data?
    @discardableResult func write(_ data: Data, account: String) -> Bool
    func delete(account: String)
}

public final class PendingInviteStore {
    /// How long a parked invite stays offered.
    public static let lifetime: TimeInterval = 60 * 60
    /// A record dated further than this into the future means the clock
    /// moved (or the record is garbage) — treat it as stale, not as "fresh
    /// for another day".
    static let futureSkew: TimeInterval = 5 * 60
    static let account = "pending-add-link"

    /// The apps' store (the Keychain). Tests build their own over a fake.
    public static let shared = PendingInviteStore(backend: KeychainPendingInviteBackend())

    private let backend: PendingInviteBackend
    private let now: () -> Date

    public init(backend: PendingInviteBackend, now: @escaping () -> Date = Date.init) {
        self.backend = backend
        self.now = now
    }

    /// Park a link the member is about to confirm. Only a valid invite is
    /// ever written — the caller's validation is re-checked here so nothing
    /// else can end up in the item. Re-saving the SAME link keeps its
    /// original time (a second delivery of one tap mustn't extend it).
    /// Returns whether the link is parked. A failed write leaves nothing
    /// behind (the backend refuses rather than store it somewhere less
    /// protected) — the invite then lives only as long as this run, as
    /// before; the sheet still shows it.
    @discardableResult
    public func save(_ link: String) -> Bool {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard parseJoinLink(trimmed) != nil else { return false }
        if let existing = record(), existing.link == trimmed, !isStale(existing) { return true }
        let rec = PendingInviteRecord(link: trimmed, savedAt: now().timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(rec) else { return false }
        if backend.write(data, account: Self.account) { return true }
        clear() // never leave an older link parked in place of the one that just failed
        return false
    }

    /// The parked link, if one is still fresh. A stale or unreadable record
    /// is deleted on the way past, so an expired secret doesn't linger.
    public func load() -> String? {
        guard let data = backend.read(account: Self.account) else { return nil }
        guard let rec = try? JSONDecoder().decode(PendingInviteRecord.self, from: data),
              !isStale(rec), parseJoinLink(rec.link) != nil else {
            clear()
            return nil
        }
        return rec.link
    }

    /// Forget the parked link — it was used, cancelled, or the member signed out.
    public func clear() {
        backend.delete(account: Self.account)
    }

    /// Clear only if the parked link is THIS one — so finishing an older
    /// sheet can't drop a newer link that arrived meanwhile.
    public func clear(ifLink link: String) {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if record()?.link == trimmed { clear() }
    }

    private func record() -> PendingInviteRecord? {
        backend.read(account: Self.account).flatMap { try? JSONDecoder().decode(PendingInviteRecord.self, from: $0) }
    }

    func isStale(_ rec: PendingInviteRecord) -> Bool {
        Self.isStale(savedAt: rec.savedAt, now: now().timeIntervalSince1970)
    }

    /// Pure expiry rule: older than `lifetime`, or implausibly in the future.
    static func isStale(savedAt: Double, now: Double) -> Bool {
        let age = now - savedAt
        return age >= lifetime || age < -futureSkew
    }
}

/// The Keychain behind PendingInviteStore.
///
/// Access group: this app's own application-identifier group
/// (`<team>.<bundle id>`), which every signed app holds implicitly — NOT the
/// shared `…messenger.shared` group the identities live in. The shared group
/// exists so the share and notification extensions can read identities; an
/// in-flight invite is none of their business, so it stays where only the
/// app that received it can read it. Leaving the group unset wouldn't do
/// that: the default group is the FIRST entry in keychain-access-groups,
/// which is the shared one. A build signed some other way (ad-hoc dev
/// builds) can't write to the named group — and then the write simply
/// FAILS: there is deliberately no fallback to the default (shared,
/// extension-readable) group. Losing the invite on a relaunch is the safer
/// failure than parking its secret where the extensions can read it.
///
/// Service is the store's usual "com.lchat.client", so sign-out's
/// AppReset.wipeAll (a whole-service delete) takes the pending invite with it.
public final class KeychainPendingInviteBackend: PendingInviteBackend {
    private let service = "com.lchat.client"
    private static let teamPrefix = "J5NDF5PCD8."

    public init() {}

    private var ownGroup: String? {
        Bundle.main.bundleIdentifier.map { Self.teamPrefix + $0 }
    }

    private func base(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            // Explicitly never iCloud Keychain.
            kSecAttrSynchronizable as String: false,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    public func read(account: String) -> Data? {
        // Only ever from our own group — the one place it's written.
        guard let ownGroup else { return nil }
        var q = base(group: ownGroup)
        q[kSecAttrAccount as String] = account
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    public func write(_ data: Data, account: String) -> Bool {
        delete(account: account)
        guard let ownGroup else { return false }
        var add = base(group: ownGroup)
        add[kSecAttrAccount as String] = account
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public func delete(account: String) {
        // No group on the delete: it matches every group this app can see,
        // so no copy of a secret survives a clear wherever it sits.
        var q = base(group: nil)
        q[kSecAttrAccount as String] = account
        SecItemDelete(q as CFDictionary)
    }
}
