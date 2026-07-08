import Foundation
import Security

// 🤖 Dev-only full reset: wipes everything the app persists — Keychain
// identities, thread keys, the home session, UserDefaults, and the on-disk
// stores — so the next launch is a true first run. This exists because
// Keychain items SURVIVE an app uninstall on iOS: deleting the app and
// reinstalling brings every identity straight back, which makes first-run
// flows untestable. Only Debug UI ever calls this.
public enum DevReset {
    public static func wipeAll() {
        // Whole-service deletes (no account = every item), with and without
        // the app-family access group — matching how the stores write.
        for service in ["com.lchat.client", "com.lchat.client.threadkeys"] {
            for withGroup in [true, false] {
                var query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecUseDataProtectionKeychain as String: true,
                ]
                if withGroup {
                    // Same group constant as Keychain/SharedThreadKeys.
                    query[kSecAttrAccessGroup as String] =
                        "J5NDF5PCD8.com.elevenmessenger.messenger.shared"
                }
                SecItemDelete(query as CFDictionary)
            }
        }
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        let fm = FileManager.default
        for dir: FileManager.SearchPathDirectory in [.applicationSupportDirectory,
                                                     .cachesDirectory, .documentDirectory] {
            for url in fm.urls(for: dir, in: .userDomainMask) {
                for item in (try? fm.contentsOfDirectory(at: url,
                                                         includingPropertiesForKeys: nil)) ?? [] {
                    try? fm.removeItem(at: item)
                }
            }
        }
        try? fm.removeItem(at: fm.temporaryDirectory)
    }
}
