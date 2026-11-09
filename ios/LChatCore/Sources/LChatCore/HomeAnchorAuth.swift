import AuthenticationServices
import Foundation

// 🤖 The identity anchors — Sign in with Apple and email codes (issues
// #1091/#1112) — as native doors. An anchor verify answers exactly like a
// passkey ceremony finish ({token, proof, created}), but no PRF is in play,
// so an anchor session AUTHENTICATES and can never DECRYPT: the backup blob
// stays sealed until a passkey sign-in supplies the PRF. These are the small
// client calls over home's endpoints (siwa.go / email.go), riding
// HomeClient's base + plumbing; sheet presentation belongs to each
// platform's UI (SwiftUI's SignInWithAppleButton on iOS).

extension HomeClient {
    /// What every anchor verify answers — the same shape as a ceremony
    /// finish, plus whether the account was created on the spot (the
    /// seamless front door: an unknown Apple ID / address becomes a fresh
    /// account, no separate registration).
    public struct AnchorFinish: Decodable {
        public let token: String
        public let proof: String?
        public let created: Bool?

        public init(token: String, proof: String?, created: Bool?) {
            self.token = token
            self.proof = proof
            self.created = created
        }
    }

    /// POST /api/siwa/verify — Apple's signed identity token in, a session
    /// out. The nonce must be the very string the sheet's request carried;
    /// home compares the token's nonce claim against it verbatim.
    public func siwaVerify(identityToken: String, nonce: String) async throws -> AnchorFinish {
        try await postJSON("/api/siwa/verify",
                           ["identity_token": identityToken, "nonce": nonce])
    }

    /// POST /api/email/request — send the 6-digit code (15-minute,
    /// single-use). The server answers the same 200 known-or-not (no
    /// account enumeration), so success only ever means "sent".
    public func emailRequest(email: String) async throws {
        struct Sent: Decodable { let sent: Bool? }
        let _: Sent = try await postJSON("/api/email/request", ["email": email])
    }

    /// POST /api/email/verify — the typed code in, a session out.
    public func emailVerify(email: String, code: String) async throws -> AnchorFinish {
        try await postJSON("/api/email/verify", ["email": email, "code": code])
    }

    /// POST /api/oidc/{provider}/verify — a Google/Microsoft identity token
    /// in, a session out (oidc.go answers the same contract as SiwA). The
    /// nonce is the very string the authorize URL carried; home checks the
    /// token's nonce claim against it verbatim.
    public func oidcVerify(provider: String, identityToken: String, nonce: String) async throws -> AnchorFinish {
        try await postJSON("/api/oidc/\(provider)/verify",
                           ["identity_token": identityToken, "nonce": nonce])
    }

    /// POST /api/oidc/github/verify — GitHub's single-use code in, a session
    /// out; the server holds the client secret and does the exchange
    /// (github.go), so no token or nonce ever reaches the client.
    public func githubVerify(code: String) async throws -> AnchorFinish {
        try await postJSON("/api/oidc/github/verify", ["code": code])
    }

    /// GET /api/features' doors block — which web-flow doors this home
    /// server has lit, plus GitHub's per-instance client id. Nil on any
    /// error or an older server: callers simply don't show those doors.
    public struct SigninDoors: Decodable, Equatable, Sendable {
        public let google: Bool?
        public let microsoft: Bool?
        public let githubClientID: String?
        enum CodingKeys: String, CodingKey {
            case google, microsoft
            case githubClientID = "github_client_id"
        }
    }

    public func signinDoors() async -> SigninDoors? {
        struct R: Decodable { let doors: SigninDoors? }
        guard let (data, resp) = try? await URLSession.shared.data(from: base.appending(path: "/api/features")),
              (resp as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return (try? JSONDecoder().decode(R.self, from: data))?.doors
    }

    private func postJSON<T: Decodable>(_ path: String, _ body: [String: String]) async throws -> T {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// The Apple door's non-UI halves: the nonce and the token extraction.
public enum HomeAnchorAuth {
    /// 32 random bytes as hex — set as the Apple request's nonce AND sent in
    /// the verify body, the SAME string both times (home compares the
    /// identity token's nonce claim verbatim; no hashing convention rides in
    /// between, unlike some SiwA integrations).
    public static func mintNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The signed JWT out of Apple's credential (UTF-8 bytes on the wire).
    public static func identityToken(from credential: ASAuthorizationAppleIDCredential) -> String? {
        credential.identityToken.flatMap { String(data: $0, encoding: .utf8) }
    }
}
