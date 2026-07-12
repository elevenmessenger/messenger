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
        // This user's uid on the owning instance: the NSE compares it to a
        // reaction event's targetUid to show "X reacted" only to the reacted-to
        // message's author. Optional so entries parked by older builds still
        // decode (they fall back to the quiet non-author path).
        public var myUid: String?
        // This thread's members, uid → the name THIS member shows for them
        // (per-viewer names resolved, #577) — the NSE names senders with it
        // instead of the payload's snapshot. Optional: older entries decode
        // and fall back to the snapshot.
        public var names: [String: String]?
        // This user muted the chat (#578): the NSE delivers its pushes as
        // passive, silent entries. Belt-and-braces — the server already skips
        // pushes for muted threads; this covers entries parked before an
        // unmute raced a stale park, and older servers. Optional so entries
        // parked by older builds decode as unmuted.
        public var muted: Bool?
    }

    private static let service = "com.lchat.client.threadkeys"
    // TeamID prefix + shared suffix; only valid with the keychain-sharing
    // entitlement (paid signing). See the go-live notes in ios/README.md.
    private static let accessGroup = "J5NDF5PCD8.com.elevenmessenger.messenger.shared"

    // Every ThreadStore.refresh re-parks every thread — but a Keychain write
    // costs 5-50ms ON MAIN, so a busy instance stalled scrolling for hundreds
    // of ms per refresh. Skip unchanged payloads (the overwhelmingly common
    // case) and do the real writes off the main thread (Keychain is
    // thread-safe).
    private static var savedFingerprints: [String: Int] = [:]
    private static let fingerprintLock = NSLock()
    private static let writeQueue = DispatchQueue(label: "shared-thread-keys", qos: .utility)

    public static func save(threadID: String, entry: Entry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let fingerprint = data.hashValue
        fingerprintLock.lock()
        let unchanged = savedFingerprints[threadID] == fingerprint
        if !unchanged { savedFingerprints[threadID] = fingerprint }
        fingerprintLock.unlock()
        if unchanged { return }
        writeQueue.async { write(threadID: threadID, data: data) }
    }

    private static func write(threadID: String, data: Data) {
        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: threadID,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        base[kSecAttrAccount as String] = threadID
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

// The muted-people set (#578), parked for the notification extension the way
// SharedThreadKeys parks thread keys: the NSE decides AFTER decrypting whether
// the sender is muted (the uid rides inside the ciphertext, so the server —
// which never learns who's muted — can't skip these pushes for us), and goes
// passive when they are. One entry per instance origin; plaintext uids are
// fine here — the shared keychain is the same trust domain as the parked
// thread keys beside them. Refreshed whenever the prefs blob loads or saves.
public enum SharedMutedPeople {
    private static let service = "com.lchat.client.mutedpeople"
    private static let accessGroup = "J5NDF5PCD8.com.elevenmessenger.messenger.shared"

    // Same skip-unchanged + off-main write posture as SharedThreadKeys —
    // saves fire on every prefs load and a Keychain write costs main-thread ms.
    private static var savedFingerprints: [String: Int] = [:]
    private static let fingerprintLock = NSLock()
    private static let writeQueue = DispatchQueue(label: "shared-muted-people", qos: .utility)

    public static func save(origin: String, uids: Set<String>) {
        guard let data = try? JSONEncoder().encode(uids.sorted()) else { return }
        let fingerprint = data.hashValue
        fingerprintLock.lock()
        let unchanged = savedFingerprints[origin] == fingerprint
        if !unchanged { savedFingerprints[origin] = fingerprint }
        fingerprintLock.unlock()
        if unchanged { return }
        writeQueue.async { write(origin: origin, data: data) }
    }

    private static func write(origin: String, data: Data) {
        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: origin,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemDelete(base as CFDictionary)
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return }
        // No sharing entitlement (dev build): keep it app-local; the NSE then
        // simply sees nobody muted — the banner degrades, never errors.
        base.removeValue(forKey: kSecAttrAccessGroup as String)
        add.removeValue(forKey: kSecAttrAccessGroup as String)
        SecItemDelete(base as CFDictionary)
        SecItemAdd(add as CFDictionary, nil)
    }

    public static func lookup(origin: String) -> Set<String> {
        for withGroup in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: origin,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            if withGroup { query[kSecAttrAccessGroup as String] = accessGroup }
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data,
               let uids = try? JSONDecoder().decode([String].self, from: data) {
                return Set(uids)
            }
        }
        return []
    }
}
