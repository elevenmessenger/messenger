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
    case "elevenmessenger":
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
