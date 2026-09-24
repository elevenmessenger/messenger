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
/// through the same way everywhere. Receivers still never join: the result
/// pre-fills the confirm sheet, whose tap is the consent.
public func pendingInviteLink(fromOpenedURL url: URL) -> String? {
    guard let link = inviteLink(fromOpenedURL: url), parseJoinLink(link) != nil else { return nil }
    return link
}

/// 🤖 The identity this device already holds for an invite's space, if any —
/// matched by origin (a SavedInstance's id). Used after a sign-in that ran
/// from the add-from-link sheet: when the restore just brought this space
/// back from the member's account, opening it beats spending the invite on
/// a second, duplicate membership.
public func savedInstance(forInviteLink link: String, in instances: [SavedInstance]) -> SavedInstance? {
    guard let origin = parseJoinLink(link)?.origin else { return nil }
    func norm(_ s: String) -> String {
        var s = s.lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
    let want = norm(origin)
    return instances.first { norm($0.origin) == want }
}

// Validate a new-format `/join/<slug>#<T>` link and reduce it to (origin, joinURL).
// The fragment secret may carry the "e1." app-hint prefix or not (older links) —
// both pass; join.js strips the prefix. Legacy `#k=` links are rejected — this
// client targets only the keypair model.
public func parseJoinLink(_ raw: String) -> (origin: String, joinURL: URL)? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let c = URLComponents(string: trimmed),
          let scheme = c.scheme, let host = c.host,
          scheme == "http" || scheme == "https",
          c.path.contains("/join/"),
          let frag = c.fragment, !frag.isEmpty, !frag.contains("k="),
          let joinURL = URL(string: trimmed)
    else { return nil }
    var o = URLComponents()
    o.scheme = scheme
    o.host = host
    o.port = c.port
    guard let origin = o.url else { return nil }
    return (origin.absoluteString, joinURL)
}
