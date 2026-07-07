import Foundation
import Security

// Keychain-backed JSON storage. The saved instances live here (not UserDefaults)
// because each carries its user *private* key — the "key is load-bearing" rule
// from CLAUDE.md.
//
// Every query sets kSecUseDataProtectionKeychain so Mac Catalyst uses the same
// iOS-style data-protection keychain instead of the legacy file-based macOS
// keychain. Without it the sandboxed Mac app's writes fail silently and nothing
// persists — the saved-chats list comes back empty on every launch. (On iOS the
// flag is a no-op; the data-protection keychain is already the only one.)
public enum Keychain {
    private static let service = "com.lchat.client"

    public static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = try? JSONDecoder().decode(T.self, from: data)
        else { return nil }
        return value
    }

    /// Returns whether the item actually landed in the keychain — ad-hoc dev
    /// builds can lack the entitlement the data-protection keychain requires,
    /// in which case SecItemAdd fails and callers need a fallback.
    @discardableResult
    public static func save<T: Encodable>(_ value: T, account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public static func clear(account: String) {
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
