import Combine
import Foundation

// 🤖 How a space is named on screen (Paul, 2026-11-05): by its NAME (the
// admin-set branding — plaintext by design) and photo, never its technical
// address. A sqid subdomain like "cnz.11ch.at" means nothing to a person, so
// it stays off every label, title, tooltip and accessibility string. The
// address survives in exactly two places, both here so the rule has one home:
//   - twinDetails: telling apart two spaces that wear the same label (two
//     "Family"s, or several still-unnamed spaces);
//   - whereLine: the quiet anti-spoofing line on an invite for a space
//     OUTSIDE Eleven's own hosting (a custom domain / self-hosted server),
//     where the address is the one thing worth a glance.
// The web twins live in home/web/static/serverlist.js (spaceLabel,
// spaceDetails) and joinreturn.js (elevenHosted, joinWhereLine) — keep them in
// step.
public enum SpaceNaming {
    /// The label for a space whose name isn't known yet (a fresh create before
    /// its setup conversation names it; a sealed name not yet decrypted).
    public static let unnamed = "Unnamed space"

    /// The space's real name, or "" when it has none. A name equal to the
    /// host is an old address-only stub (the home list once saved the host as
    /// the name), and reads as unnamed.
    public static func name(_ groupName: String, host: String) -> String {
        let n = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n.caseInsensitiveCompare(host) == .orderedSame { return "" }
        return n
    }

    /// What a person sees for the space: its name, else `unnamed`.
    public static func label(_ groupName: String, host: String) -> String {
        let n = name(groupName, host: host)
        return n.isEmpty ? unnamed : n
    }

    /// id → the address, but ONLY for entries whose label collides with
    /// another entry's; every other id maps to "". The one case where the
    /// address earns (secondary) screen space: it's all that tells twins apart.
    public static func twinDetails(_ entries: [(id: String, label: String, host: String)]) -> [String: String] {
        var counts: [String: Int] = [:]
        for e in entries { counts[e.label.lowercased(), default: 0] += 1 }
        var out: [String: String] = [:]
        for e in entries { out[e.id] = (counts[e.label.lowercased()] ?? 0) > 1 ? e.host : "" }
        return out
    }

    /// The domains Eleven itself hosts spaces under. Every page there is
    /// Eleven's own code, so the address adds nothing a person can act on.
    /// 11relay.com is deliberately absent: a relay fronts whatever server
    /// someone runs locally.
    static let elevenHostedDomains = ["11ch.at", "elevenmessenger.com"]

    public static func elevenHosted(_ origin: String) -> Bool {
        guard let c = URLComponents(string: origin), c.scheme == "https", c.port == nil,
              let host = c.host?.lowercased() else { return false }
        return elevenHostedDomains.contains { host.hasSuffix("." + $0) }
    }

    /// The invite card's quiet anti-spoofing line: "" for an Eleven-hosted
    /// space, else where the space lives. Mirrors web joinWhereLine.
    public static func whereLine(origin: String) -> String {
        if elevenHosted(origin) { return "" }
        guard let c = URLComponents(string: origin), let host = c.host, !host.isEmpty else { return "" }
        let shown = c.port.map { "\(host):\($0)" } ?? host
        return "This space lives at \(shown)."
    }
}

public extension Array where Element == SavedInstance {
    /// id → the address for spaces whose label collides with another saved
    /// space's ("" for every other id) — SpaceNaming.twinDetails over the list.
    var twinDetails: [String: String] {
        SpaceNaming.twinDetails(map { (id: $0.id, label: $0.displayName, host: $0.hostLabel) })
    }

    /// The label to show in a one-line picker/menu: the name, plus the
    /// address only when a twin needs telling apart.
    func pickerLabel(for inst: SavedInstance) -> String {
        let d = twinDetails[inst.id] ?? ""
        return d.isEmpty ? inst.displayName : "\(inst.displayName) (\(d))"
    }
}

/// The name + photo an invite's space shows on the add-from-link cards, read
/// from the destination itself (public /api/group + /api/server-avatar —
/// plaintext branding, no key needed), so it isn't a link-supplied claim. A
/// sealed space (or an unreachable one) stays unnamed and photoless, and the
/// copy falls back to "a space". The read goes to the invite's own host — the
/// same server the member is about to join (iOS only ever shows links that
/// arrived from outside; the Mac reads once a pasted link parses).
@MainActor
public final class InviteSpacePreview: ObservableObject {
    @Published public private(set) var name: String = ""
    @Published public private(set) var photo: Data?
    /// The origin the latest load is for — a slower, older read never lands.
    private var current: String?
    /// The origin `name`/`photo` describe, so a re-run for the same link keeps
    /// them on screen while it refreshes (and a failed first read can retry —
    /// nothing is cached as "done").
    private var shown: String?

    public init() {}

    public func load(origin: String?) async {
        current = origin
        guard let origin, let base = URL(string: origin) else {
            name = ""; photo = nil; shown = nil
            return
        }
        if shown != origin { name = ""; photo = nil }
        let api = LChatAPI(baseURL: base, token: "")
        let info = await api.serverInfo()
        guard current == origin, !Task.isCancelled else { return } // the link changed under us
        shown = origin
        name = SpaceNaming.name(info.name, host: base.host ?? "")
        if info.hasAvatar, let data = await api.serverAvatar(), current == origin {
            photo = data
        } else if !info.hasAvatar {
            photo = nil
        }
    }
}
