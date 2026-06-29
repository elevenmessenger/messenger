import Foundation
import Security

// Keychain-backed JSON storage. The saved chats live here (not UserDefaults)
// because their invite URLs carry the group key — the "key is load-bearing" rule
// from CLAUDE.md.
enum Keychain {
    private static let service = "com.lchat.client"

    static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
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

    static func save<T: Encodable>(_ value: T, account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func clear(account: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}

// The persisted list of chats.
enum ChatsStore {
    private static let account = "chats"
    static func load() -> [SavedChat] { Keychain.load([SavedChat].self, account: account) ?? [] }
    static func save(_ chats: [SavedChat]) { Keychain.save(chats, account: account) }
}

// Legacy single-session slot, kept only to migrate old installs into the list.
enum SessionStore {
    private static let account = "session"
    static func load() -> Session? { Keychain.load(Session.self, account: account) }
    static func clear() { Keychain.clear(account: account) }
}
