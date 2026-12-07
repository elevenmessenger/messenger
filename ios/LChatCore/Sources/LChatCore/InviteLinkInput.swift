import Foundation

// 🤖 Checking a link the member typed or pasted into an "Add from a link"
// field (iOS's paste field, the Mac's Add-from-link sheet). parseJoinLink is
// the yes/no; this adds the WHY for a no, so the field can say something
// useful in an inline line instead of just refusing — the commonest miss is
// a link copied without its #part (the secret), which looks fine to the eye.
// Pure and shared so the two apps say the same thing.

public enum InviteLinkProblem: Equatable {
    /// Not an invite link at all (random text, a message permalink, …).
    case notAnInvite
    /// An invite address with the part after "#" missing — the secret.
    case missingSecret
    /// An old-style "#k=" invite this app can't use.
    case oldStyle
}

public enum InviteLinkCheck: Equatable {
    /// Nothing typed yet — no verdict, no line.
    case empty
    /// A usable invite; carries the link to hand to the confirm sheet
    /// (trimmed, and unwrapped if it was the app's own add-link form).
    case valid(String)
    case invalid(InviteLinkProblem)

    public var link: String? {
        if case .valid(let l) = self { return l }
        return nil
    }
}

public enum InviteLinkInput {
    public static func check(_ raw: String) -> InviteLinkCheck {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        // The web join page's "Open in the app" link, pasted instead of
        // tapped — reduce it to the invite inside.
        let candidate: String
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme == "elevenmessenger" || scheme.hasPrefix("elevenmessenger.") {
            guard let inner = inviteLink(fromOpenedURL: url) else { return .invalid(.notAnInvite) }
            candidate = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            candidate = trimmed
        }
        // A one-time invite, or an open join link (`/ask#l=…`, JoinKnock).
        if linkOrigin(candidate) != nil { return .valid(candidate) }
        return .invalid(problem(candidate))
    }

    /// Why a link failed parseJoinLink — only the shapes worth a specific
    /// line; everything else is "not an invite".
    static func problem(_ s: String) -> InviteLinkProblem {
        guard let c = URLComponents(string: s),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host?.lowercased(), !host.isEmpty else { return .notAnInvite }
        let looksLikeInvite = c.path.contains("/join/") || c.path == "/ask"
            || (shortLinkApexes.contains(host) && isShortLinkLabel(String(c.path.dropFirst())))
        guard looksLikeInvite else { return .notAnInvite }
        let frag = c.percentEncodedFragment ?? ""
        if frag.contains("k=") { return .oldStyle }
        if frag.isEmpty || SpaceClaim.inviteSecret(fromFragment: frag) == nil { return .missingSecret }
        return .notAnInvite
    }

    /// The inline line under the field for a link that doesn't work.
    public static func message(_ problem: InviteLinkProblem) -> String {
        switch problem {
        case .notAnInvite:
            return "That doesn't look like an invite link. Copy the whole link, including the part after #."
        case .missingSecret:
            return "That link is missing its last part. Copy the whole link, including the part after #."
        case .oldStyle:
            return "That's an older kind of invite this app can't open. Ask for a new invite link."
        }
    }
}
