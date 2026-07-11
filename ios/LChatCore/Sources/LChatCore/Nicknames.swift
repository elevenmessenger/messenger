import Foundation

// Per-viewer names (#577): what *I* call people, independent of the name they
// publish. The map is one blob on the server, sealed to the member's OWN
// public key (ECIES) — other members can't open it; the member's devices,
// which share the keypair, can. The two RULES here are pure twins of
// web/static/ui.js displayNameFor / renameNotice — the single source both
// platforms mirror; drift is a bug (NicknamesTests pins them).

public struct NicknameEntry: Codable, Equatable, Sendable {
    /// What the viewer calls them.
    public var name: String
    /// The published label the viewer last acknowledged — rename detection
    /// compares against it, so each rename asks exactly once.
    public var seen: String

    public init(name: String, seen: String) {
        self.name = name
        self.seen = seen
    }
}

public enum Nicknames {
    /// The name to show: the viewer's own name for someone wins over the name
    /// they publish. "" when neither exists (callers pick their own fallback).
    public static func displayName(_ nick: NicknameEntry?, label: String?) -> String {
        if let nick, !nick.name.isEmpty { return nick.name }
        return label ?? ""
    }

    /// When the published name has moved on from what the viewer last
    /// acknowledged, they get a choice (keep my name / use theirs) — nil when
    /// there's nothing to ask: no nickname, no published name yet, the change
    /// is already acknowledged, or they renamed to exactly what I call them.
    public static func renameNotice(_ nick: NicknameEntry?, label: String?) -> (from: String, to: String)? {
        guard let nick, !nick.name.isEmpty, let label, !label.isEmpty else { return nil }
        if label == nick.seen || label == nick.name { return nil }
        return (from: nick.name, to: label)
    }

    // The blob's JSON shape — { v: 1, names: { uid: { name, seen } } },
    // exactly what the web seals (shell.js saveNicknamesNow).
    private struct Blob: Codable {
        var v: Int
        var names: [String: NicknameEntry]
    }

    /// Opens a sealed nicknames blob with the member's PKCS#8 private key.
    public static func open(blobB64: String, privPkcs8B64: String) throws -> [String: NicknameEntry] {
        let plain = try ECIES.open(sealedB64: blobB64, privPkcs8B64: privPkcs8B64)
        return (try JSONDecoder().decode(Blob.self, from: plain)).names
    }

    /// Seals a nicknames map to the member's own public key.
    public static func seal(_ names: [String: NicknameEntry], recipientPubB64: String) throws -> String {
        let plain = try JSONEncoder().encode(Blob(v: 1, names: names))
        return try ECIES.seal(bytes: plain, recipientPubB64: recipientPubB64)
    }
}
