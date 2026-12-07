import Foundation

// Invite-link parsing, shared by the iOS and Mac targets (and standalone-testable
// like Crypto.swift — Foundation only, no UI imports).
//
// Two kinds of URL reach the apps from outside:
//   - the custom scheme the web welcome page fires:
//       elevenmessenger://add?url=<urlencoded https invite link>
//   - a universal link: the raw https invite link itself, #fragment included.
// `inviteLink(fromOpenedURL:)` reduces either to the https invite-link string;
// validating that string is the caller's job (each platform has its own parser).
public func inviteLink(fromOpenedURL url: URL) -> String? {
    switch url.scheme {
    // Mac dev alts register a suffixed scheme (elevenmessenger.alt-<slug>,
    // see MacHomeSignIn.urlScheme) so a handoff lands in the alt rather than
    // the release app — the add form is the same under either.
    case .some(let s) where s == "elevenmessenger" || s.hasPrefix("elevenmessenger."):
        // elevenmessenger://add?url=… — URLComponents percent-decodes the value.
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.host == "add",
              let link = c.queryItems?.first(where: { $0.name == "url" })?.value
        else { return nil }
        return link
    case "http", "https":
        return url.absoluteString
    default:
        return nil
    }
}

/// 🤖 An opened URL (custom scheme or universal link) reduced to a VALID
/// invite link — the one gate both apps' receivers share (the iOS onOpenURL,
/// the Mac's onOpenURL + its NSUserActivity universal-link path), so a URL
/// that isn't an invite (a message permalink, a stray https link) falls
/// through the same way everywhere. Open join links (`/ask#l=…`) pass too. Receivers still never join: the result
/// pre-fills the confirm sheet, whose tap is the consent.
public func pendingInviteLink(fromOpenedURL url: URL) -> String? {
    guard let link = inviteLink(fromOpenedURL: url), linkOrigin(link) != nil else { return nil }
    return link
}

/// 🤖 The identity this device already holds for an invite's space, if any —
/// matched by origin (a SavedInstance's id). Used after a sign-in that ran
/// from the add-from-link sheet: when the restore just brought this space
/// back from the member's account, opening it beats spending the invite on
/// a second, duplicate membership.
public func savedInstance(forInviteLink link: String, in instances: [SavedInstance]) -> SavedInstance? {
    guard let origin = linkOrigin(link) else { return nil }
    func norm(_ s: String) -> String {
        var s = s.lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
    let want = norm(origin)
    return instances.first { norm($0.origin) == want }
}

// 🤖 Short invite links (docs/short-links.md): a space at <label>.11ch.at
// shares https://11ch.at/<label>#e1.<T>, which the apex redirects to
// https://<label>.11ch.at/join/join (the browser carries the fragment along).
// The apps never need the redirector: parseJoinLink expands the short form
// locally. The apex list is compiled in — never taken from a server — so a
// compromised instance can't point the short form, and the secret riding it,
// at a domain it controls. Pinned with invite.js and the Go twins by
// test/invite-links.vectors.json (InviteLinkVectorTests).
public let shortLinkApexes = ["11ch.at", "dev.11ch.at"]

/// The space label a short link may name: the provisioner's sqid alphabet
/// (lowercase base36), 3–32 characters.
func isShortLinkLabel(_ s: String) -> Bool {
    guard s.count >= 3, s.count <= 32 else { return false }
    return s.unicodeScalars.allSatisfy { $0.isASCII && (("a"..."z").contains($0) || ("0"..."9").contains($0)) }
}

/// "https://cnz.11ch.at" → "https://11ch.at/cnz"; "" when the origin has no
/// short form (custom domains, hyphenated canaries, ports, http).
public func shortInviteBase(origin: String) -> String {
    guard origin.hasPrefix("https://") else { return "" }
    let host = String(origin.dropFirst("https://".count)).lowercased()
    guard !host.isEmpty, !host.contains(where: { ":/@".contains($0) }) else { return "" }
    for apex in shortLinkApexes where host.hasSuffix("." + apex) {
        let label = String(host.dropLast(apex.count + 1))
        if isShortLinkLabel(label) { return "https://\(apex)/\(label)" }
    }
    return ""
}

/// invite.js buildInviteLink: the shareable link for an invite secret.
/// `shortLinks` is the server's yes/no (LChatAPI.shortLinksLive);
/// `hintsSealed` means the name/branding key also ride the invite's sealed
/// payload, so a short link can leave them out of its fragment. Long links
/// always carry them — an older app reading one only looks in the fragment.
public func buildInviteLink(origin: String, shortLinks: Bool, t: String,
                            name: String = "", b: String = "", hintsSealed: Bool = false) -> String {
    let base = shortLinks ? shortInviteBase(origin: origin) : ""
    if !base.isEmpty {
        return base + "#" + (hintsSealed ? InviteCrypto.fragment(t, name: "") : InviteCrypto.fragment(t, name: name, b: b))
    }
    return origin + "/join/join#" + InviteCrypto.fragment(t, name: name, b: b)
}

// Validate an invite link and reduce it to (origin, joinURL). Two shapes:
//   - long: `<origin>/join/<slug>#<T>` — the fragment secret may carry the
//     "e1." app-hint prefix or not (older links); legacy `#k=` links are
//     rejected (this client targets only the keypair model);
//   - short: `https://<apex>/<label>#e1.<T>`, expanded to the join page the
//     apex redirects to, so every caller sees the long shape.
public func parseJoinLink(_ raw: String) -> (origin: String, joinURL: URL)? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: trimmed),
          let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(), !host.isEmpty,
          scheme == "http" || scheme == "https",
          c.user == nil, c.password == nil,
          let frag = c.percentEncodedFragment, !frag.isEmpty, !frag.contains("k="),
          SpaceClaim.inviteSecret(fromFragment: frag) != nil
    else { return nil }
    if c.path.contains("/join/") {
        guard let joinURL = URL(string: trimmed) else { return nil }
        var o = URLComponents()
        o.scheme = scheme
        o.host = host
        o.port = c.port
        guard let origin = o.url else { return nil }
        return (origin.absoluteString, joinURL)
    }
    let label = String(c.percentEncodedPath.dropFirst())
    guard scheme == "https", c.port == nil, shortLinkApexes.contains(host),
          c.percentEncodedPath.hasPrefix("/"), isShortLinkLabel(label),
          frag.hasPrefix("e1.") else { return nil }
    let origin = "https://\(label).\(host)"
    guard let joinURL = URL(string: origin + "/join/join#" + frag) else { return nil }
    return (origin, joinURL)
}
