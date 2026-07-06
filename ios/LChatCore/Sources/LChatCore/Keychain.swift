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
// it holds the user private keys — but ad-hoc/dev builds can't always mint the
// data-protection entitlement, so a failed keychain save falls back to a JSON file
// in Application Support (the Mac scaffold hit the same wall and made the same
// trade-off). A ship build with real signing takes the keychain path only.
public enum InstancesStore {
    private static let account = "instances"

    public static func load() -> [SavedInstance] {
        Keychain.load([SavedInstance].self, account: account) ?? fileLoad() ?? []
    }

    public static func save(_ instances: [SavedInstance]) {
        if Keychain.save(instances, account: account) {
            try? FileManager.default.removeItem(at: fileURL) // don't leave a stale copy behind
        } else if let data = try? JSONEncoder().encode(instances) {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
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
