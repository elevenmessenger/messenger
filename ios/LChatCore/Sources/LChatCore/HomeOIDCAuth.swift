import Foundation

// 🤖 The web-flow doors — Google, Microsoft, GitHub — as native sign-ins
// (the client half of home/oidc.go + github.go; the server legs shipped
// first). Unlike Apple, these have no native sheet on any platform: each
// app runs an ASWebAuthenticationSession over the provider's authorize URL,
// home's /oidc/return trampoline bounces the result to
// elevenmessenger://home-oidc, and the session hands that callback straight
// back IN-PROCESS — the scheme match is the session's own, not Launch
// Services', so alt bundles with suffixed schemes work unchanged and no
// Info.plist or onOpenURL change is needed.
//
// This file is the pure half — URL builders and the callback parser —
// shared by both platforms and pinned by HomeOIDCAuthTests against home's
// Go trampoline tests (oidc_test.go / github_test.go).
public enum OIDCDoor: String, CaseIterable, Sendable {
    case google, microsoft, github

    public var display: String {
        switch self {
        case .google: return "Google"
        case .microsoft: return "Microsoft"
        case .github: return "GitHub"
        }
    }
}

public enum HomeOIDCAuth {
    /// A provider's client id is a public identifier and lives here in code,
    /// mirroring the web (home.js) verbatim. GitHub's is per-instance (prod
    /// and dev are separate GitHub OAuth apps) and rides /api/features'
    /// doors block instead — see HomeClient.signinDoors().
    public static let googleClientID =
        "981276018948-b4cr3ctqi6cr9e8rs2fmqouip1hmd9iq.apps.googleusercontent.com"
    public static let microsoftClientID = "25874cf3-213c-4124-9641-65de8a513787"

    /// ASWebAuthenticationSession's callbackURLScheme — the scheme half of
    /// home's oidcReturnScheme (elevenmessenger://home-oidc). Deliberately
    /// NOT the bundle's (possibly alt-suffixed) registered scheme: the
    /// session matches this string in-process.
    public static let callbackScheme = "elevenmessenger"

    /// The authorize URL a browser session opens. `state` must NOT start
    /// with "web." — that prefix routes home's trampoline back to the web
    /// page; anything else bounces to the native scheme. Google/Microsoft
    /// run the OIDC id_token form_post flow (nonce required — send the SAME
    /// string in the verify body so home checks the round trip); GitHub is
    /// the code-exchange flow, no nonce — the server holds the secret and
    /// swaps the code itself. Nil only for GitHub without a client id (the
    /// door is dark on that home server).
    public static func authorizeURL(_ door: OIDCDoor, base: URL, state: String,
                                    nonce: String, githubClientID: String? = nil) -> URL? {
        let redirect = base.appending(path: "/oidc/return").absoluteString
        var c: URLComponents
        switch door {
        case .google:
            c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            c.queryItems = idTokenQuery(clientID: googleClientID, redirect: redirect,
                                        state: state, nonce: nonce)
        case .microsoft:
            // The "common" endpoint admits any tenant plus personal
            // accounts — oidc.go's checkIssuer handles the per-tenant iss.
            c = URLComponents(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
            c.queryItems = idTokenQuery(clientID: microsoftClientID, redirect: redirect,
                                        state: state, nonce: nonce)
        case .github:
            guard let id = githubClientID, !id.isEmpty else { return nil }
            c = URLComponents(string: "https://github.com/login/oauth/authorize")!
            c.queryItems = [
                URLQueryItem(name: "client_id", value: id),
                URLQueryItem(name: "redirect_uri", value: redirect),
                URLQueryItem(name: "state", value: state),
            ]
        }
        return c.url
    }

    private static func idTokenQuery(clientID: String, redirect: String,
                                     state: String, nonce: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "id_token"),
            URLQueryItem(name: "response_mode", value: "form_post"),
            URLQueryItem(name: "scope", value: "openid"),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "state", value: state),
        ]
    }

    /// What the trampoline bounced back: an id_token (Google/Microsoft) or a
    /// single-use code (GitHub) — both ride the URL FRAGMENT, kept out of
    /// logs, parsed with query semantics exactly like the Mac SiwA callback.
    public struct Callback: Equatable {
        public let idToken: String?
        public let code: String?
    }

    /// Nil when the URL isn't ours, the state doesn't round-trip, or no
    /// credential rode along — every nil is "start over", never a crash.
    public static func callback(_ url: URL, state expected: String) -> Callback? {
        guard url.host == "home-oidc",
              let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment
        else { return nil }
        var frag = URLComponents()
        frag.percentEncodedQuery = raw
        let items = frag.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == expected else { return nil }
        let idToken = value("id_token")
        let code = value("code")
        guard idToken != nil || code != nil else { return nil }
        return Callback(idToken: idToken, code: code)
    }
}
