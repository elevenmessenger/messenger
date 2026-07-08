using System.Web;

namespace Eleven.Core;

// Invite-link parsing — the portable, UI-free port of ios/LChat/InviteLink.swift.
public static class InviteLink
{
    // Two kinds of URL reach the app from outside:
    //   - the custom scheme the web welcome page fires:
    //       elevenmessenger://add?url=<urlencoded https invite link>
    //   - the raw https invite link itself, #fragment included.
    // FromOpenedUrl reduces either to the https invite-link string; validating it is
    // ParseJoinLink's job.
    public static string? FromOpenedUrl(string opened)
    {
        if (!Uri.TryCreate(opened, UriKind.Absolute, out var url)) return null;
        switch (url.Scheme)
        {
            case "elevenmessenger":
                // elevenmessenger://add?url=…
                if (!string.Equals(url.Host, "add", StringComparison.OrdinalIgnoreCase)) return null;
                var q = HttpUtility.ParseQueryString(url.Query);
                return q["url"];
            case "http":
            case "https":
                return opened;
            default:
                return null;
        }
    }

    // Validate a new-format `/join/<slug>#<T>` link and reduce it to (origin, joinUrl).
    // The fragment secret may carry the "e1." app-hint prefix or not (older links) —
    // both pass; join.js strips the prefix. Legacy `#k=` links are rejected: this
    // client targets only the keypair model. Uri drops the fragment from .Query/.Host
    // parsing, so we read it from .Fragment (which includes the leading '#').
    public static (string Origin, Uri JoinUrl)? ParseJoinLink(string raw)
    {
        var trimmed = raw.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var u)) return null;
        if (u.Scheme is not ("http" or "https")) return null;
        if (!u.AbsolutePath.Contains("/join/", StringComparison.Ordinal)) return null;

        var frag = u.Fragment.TrimStart('#');
        if (frag.Length == 0 || frag.Contains("k=", StringComparison.Ordinal)) return null;

        var origin = u.GetLeftPart(UriPartial.Authority); // scheme://host[:port]
        return (origin, u);
    }
}
