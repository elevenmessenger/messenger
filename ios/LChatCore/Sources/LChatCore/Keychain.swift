import Foundation
import Security

// Keychain-backed JSON storage. The saved instances live here (not UserDefaults)
// because each carries its user *private* key — the "key is load-bearing" rule
// from AGENTS.md.
//
// Every query sets kSecUseDataProtectionKeychain so Mac Catalyst uses the same
// iOS-style data-protection keychain instead of the legacy file-based macOS
// keychain. Without it the sandboxed Mac app's writes fail silently and nothing
// persists — the saved-chats list comes back empty on every launch. (On iOS the
// flag is a no-op; the data-protection keychain is already the only one.)
public enum Keychain {
    private static let service = "com.lchat.client"
    // The app-family keychain group (same as SharedThreadKeys): lets the
    // share extension read identities to send directly. Writes try the group
    // first and fall back without it (ad-hoc dev builds lack the entitlement).
    private static let accessGroup = "J5NDF5PCD8.com.elevenmessenger.messenger.shared"

#if DEBUG
    /// 🤖 Set by a test that needs a stored sign-in: items live in here and no
    /// keychain is read or written. The Mac test host has no keychain at all
    /// (its entitlements keep it out of the real one).
    static var testItems: [String: Data]? {
        get { testLock.withLock { _testItems } }
        set { testLock.withLock { _testItems = newValue } }
    }
    private nonisolated(unsafe) static var _testItems: [String: Data]?
    private static let testLock = NSLock()
#endif

    public static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
#if DEBUG
        if let testItems { return testItems[account].flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
#endif
        for withGroup in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            if withGroup { query[kSecAttrAccessGroup as String] = accessGroup }
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data,
               let value = try? JSONDecoder().decode(T.self, from: data) {
                return value
            }
        }
        return nil
    }

    /// Returns whether the item actually landed in the keychain — ad-hoc dev
    /// builds can lack the entitlement the data-protection keychain requires,
    /// in which case SecItemAdd fails and callers need a fallback.
    @discardableResult
    public static func save<T: Encodable>(_ value: T, account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
#if DEBUG
        if testItems != nil { testItems?[account] = data; return true }
#endif
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        var grouped = base
        grouped[kSecAttrAccessGroup as String] = accessGroup
        SecItemDelete(grouped as CFDictionary)
        SecItemDelete(base as CFDictionary)
        var add = grouped
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return true }
        add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public static func clear(account: String) {
#if DEBUG
        if testItems != nil { testItems?[account] = nil; return }
#endif
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ] as CFDictionary)
    }
}

// The persisted list of instances (each with its keypair). Keychain-backed because
// it holds the user private keys — and keychain-ONLY for writes: the old
// fallback wrote the list (private keys included) as plaintext JSON to
// Application Support when a dev build lacked the data-protection entitlement,
// which violates "no key material on disk in the clear". A failed keychain
// save now simply doesn't persist — the Mac re-extracts identity from the
// webview session on next launch, the honest degradation. The legacy file
// stays READABLE so existing installs migrate: the first successful keychain
// save deletes it.
public enum InstancesStore {
    private static let account = "instances"

    public static func load() -> [SavedInstance] {
        Keychain.load([SavedInstance].self, account: account) ?? fileLoad() ?? []
    }

    public static func save(_ instances: [SavedInstance]) {
        if Keychain.save(instances, account: account) {
            try? FileManager.default.removeItem(at: fileURL) // migrate: no stale plaintext copy
        }
        // No file fallback — private keys never touch disk unencrypted.
    }

    private static var fileURL: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("lchat/instances.json")
    }

    private static func fileLoad() -> [SavedInstance]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode([SavedInstance].self, from: data)
    }
}

// 🤖 The last folded thread list per space, so re-entering one renders its
// chats instantly (ThreadStore.hydrate) instead of waiting on the network —
// loading is a first-visit-only state. Keychain, not a file: the rows carry
// unwrapped thread keys and decrypted titles/previews — the SharedThreadKeys
// posture. Presence dots are stripped on save (they're live-only state).
public enum ThreadListSnapshot {
    public struct Snap: Codable {
        public var name: String       // the space's group name (title)
        public var rows: [ChatThread]
    }

    // Refresh refires on every socket frame; skip the (5-50ms) Keychain write
    // when nothing changed — the SharedThreadKeys fingerprint trick.
    private static var savedFingerprints: [String: Int] = [:]
    private static let lock = NSLock()

    private static func account(_ origin: String) -> String { "threads-snapshot|\(origin)" }

    public static func load(origin: String) -> Snap? {
        Keychain.load(Snap.self, account: account(origin))
    }

    /// Call off the main thread (hydrate/refresh already do).
    public static func save(origin: String, name: String, rows: [ChatThread]) {
        var snap = Snap(name: name, rows: rows)
        for i in snap.rows.indices { snap.rows[i].presence = nil }
        guard let data = try? JSONEncoder().encode(snap) else { return }
        let fp = data.hashValue
        lock.lock()
        let unchanged = savedFingerprints[origin] == fp
        if !unchanged { savedFingerprints[origin] = fp }
        lock.unlock()
        guard !unchanged else { return }
        Keychain.save(snap, account: account(origin))
    }

    public static func clear(origin: String) {
        Keychain.clear(account: account(origin))
        lock.lock(); savedFingerprints[origin] = nil; lock.unlock()
    }
}

// 🤖 The most recent chat the member had open — the share extension's
// "Suggested" row. Kept in the shared-keychain group (NOT app-group defaults)
// because the decrypted title is user content: same posture as
// SharedThreadKeys, which already parks decrypted titles for the NSE.
public enum LastOpenedChat {
    public struct Entry: Codable, Equatable {
        public let origin: String
        public let thread: String
        public let title: String
    }

    // A Keychain write costs 5-50ms and note() runs at the exact moment a chat
    // opens — the one frame that must not stall. Skip re-noting the same chat
    // and do the real write off the main thread (Keychain is thread-safe; the
    // same treatment SharedThreadKeys got). #465.
    private static let writeQueue = DispatchQueue(label: "last-opened-chat", qos: .utility)
    private static var lastNoted: Entry? // touched only on writeQueue

    public static func note(origin: String, thread: String, title: String) {
        let entry = Entry(origin: origin, thread: thread, title: title)
        writeQueue.async {
            guard entry != lastNoted else { return }
            lastNoted = entry
            Keychain.save(entry, account: "last-opened-chat")
        }
    }

    public static func load() -> Entry? {
        Keychain.load(Entry.self, account: "last-opened-chat")
    }
}
