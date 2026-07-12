import Foundation

// Private moderation preferences (#578): who *I've* muted, synced across my
// devices as one blob sealed to my OWN public key — the exact posture the
// nicknames blob uses (Nicknames.swift). Nothing changes for a muted person
// and the server can't read the set; only this member's devices can.
//
// The JSON shape is the cross-platform contract — { v: 1, mutedPeople:
// ["uid", …] }, exactly what the web seals (shell.js saveModPrefsNow). Match
// it byte-for-name; drift here would silently fork the muted set per device.
public enum ModPrefs {
    private struct Blob: Codable {
        var v: Int
        // Optional on decode so a future blob that dropped/renamed the field
        // reads as "nobody muted" instead of failing the whole open.
        var mutedPeople: [String]?
    }

    /// Opens a sealed prefs blob with the member's PKCS#8 private key.
    public static func open(blobB64: String, privPkcs8B64: String) throws -> Set<String> {
        let plain = try ECIES.open(sealedB64: blobB64, privPkcs8B64: privPkcs8B64)
        return Set((try JSONDecoder().decode(Blob.self, from: plain)).mutedPeople ?? [])
    }

    /// Seals a muted-people set to the member's own public key. Sorted so the
    /// same set always seals the same plaintext (the ciphertext still varies —
    /// fresh ephemeral key — but the contract stays deterministic).
    public static func seal(_ muted: Set<String>, recipientPubB64: String) throws -> String {
        let plain = try JSONEncoder().encode(Blob(v: 1, mutedPeople: muted.sorted()))
        return try ECIES.seal(bytes: plain, recipientPubB64: recipientPubB64)
    }
}
