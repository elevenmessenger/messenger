import Foundation
import Security

// Thread keys + display titles shared with the notification extension: the APNs
// payload is ciphertext (the server never sees plaintext), so the NSE decrypts
// on-device with the key stored here. The app refreshes entries whenever a
// ThreadStore loads; the NSE only reads.
//
// Storage is the keychain (they're message keys), accessible after first unlock
// so a notification arriving while the phone is locked can still be decrypted.
// On properly-signed builds both targets opt into the same keychain access
// group; ad-hoc/dev builds can't mint that entitlement, so writes retry without
// the group (simulator keychains aren't segmented, which is what makes the
// simulator end-to-end push test work).
public enum SharedThreadKeys {
    public struct Entry: Codable {
        public let key: Data      // raw AES-GCM thread key
        public let title: String  // decrypted chat title (never stored server-side)
        public let origin: String // owning instance, for notification → chat routing
        public let group: Bool    // groups prefix the sender name in the banner
    }

    private static let service = "com.lchat.client.threadkeys"
    // TeamID prefix + shared suffix; only valid with the keychain-sharing
    // entitlement (paid signing). See the go-live notes in ios/README.md.
    private static let accessGroup = "J5NDF5PCD8.com.elevenmessenger.messenger.shared"

    public static func save(threadID: String, entry: Entry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: threadID,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemDelete(base as CFDictionary)
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return }
        // No sharing entitlement (dev build): keep it app-local so the rest of
        // the flow still works; the NSE then falls back to the generic banner.
        base.removeValue(forKey: kSecAttrAccessGroup as String)
        add.removeValue(forKey: kSecAttrAccessGroup as String)
        SecItemDelete(base as CFDictionary)
        SecItemAdd(add as CFDictionary, nil)
    }

    public static func lookup(threadID: String) -> Entry? {
        for withGroup in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: threadID,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            if withGroup { query[kSecAttrAccessGroup as String] = accessGroup }
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data,
               let entry = try? JSONDecoder().decode(Entry.self, from: data) {
                return entry
            }
        }
        return nil
    }
}
