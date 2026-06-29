import Foundation

// Thin REST client for the lchat HTTP API. Every data endpoint is token-gated;
// the token rides in the query string exactly as the web client sends it. The
// server only ever sees ciphertext and opaque blob ids.
struct LChatAPI {
    let baseURL: URL
    let token: String
    private let session = URLSession(configuration: .default)

    // MARK: Invite link parsing (mirrors chat.js `parse`)

    struct ParsedInvite {
        let baseURL: URL
        let token: String
        let keyB64: String
    }

    /// Parses `https://host/join/<token>#k=<key>` into its parts.
    static func parseInvite(_ raw: String) -> ParsedInvite? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme, let host = comps.host,
              scheme == "http" || scheme == "https"
        else { return nil }

        let token = comps.path.split(separator: "/").last.map(String.init)
        // The key lives in the fragment as `k=…` (URLComponents leaves it raw).
        var keyB64: String?
        if let frag = comps.fragment {
            for pair in frag.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.first == "k", kv.count == 2 { keyB64 = String(kv[1]) }
            }
        }
        guard let token, !token.isEmpty, let keyB64, !keyB64.isEmpty else { return nil }

        // Reduce to a clean origin URL (scheme://host[:port]).
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        guard let base = comps.url else { return nil }
        return ParsedInvite(baseURL: base, token: token, keyB64: keyB64)
    }

    // MARK: Endpoints

    static func inviteInfo(baseURL: URL, token: String) async throws -> InviteInfo {
        let url = baseURL.appending(path: "/api/invite/\(token.urlPathEscaped)")
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(InviteInfo.self, from: data)
    }

    static func claim(baseURL: URL, token: String) async {
        let url = baseURL.appending(path: "/api/invite/\(token.urlPathEscaped)/claim")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        _ = try? await URLSession.shared.data(for: req)
    }

    func groupName() async -> String {
        let url = baseURL.appending(path: "/api/group")
        guard let (data, _) = try? await session.data(from: url),
              let obj = try? JSONDecoder().decode([String: String].self, from: data),
              let name = obj["name"]
        else { return "lchat" }
        return name
    }

    func messages(after: Int64) async throws -> [ServerMessage] {
        var comps = URLComponents(url: baseURL.appending(path: "/api/messages"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "after", value: String(after)),
        ]
        let (data, _) = try await session.data(from: comps.url!)
        struct Resp: Codable { let messages: [ServerMessage]? }
        return try JSONDecoder().decode(Resp.self, from: data).messages ?? []
    }

    /// Uploads encrypted bytes, returns the new blob id.
    func upload(_ data: Data) async throws -> String {
        var comps = URLComponents(url: baseURL.appending(path: "/api/upload"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (respData, _) = try await session.upload(for: req, from: data)
        struct Resp: Codable { let id: String }
        return try JSONDecoder().decode(Resp.self, from: respData).id
    }

    /// Downloads encrypted attachment bytes by id.
    func blob(id: String) async throws -> Data {
        var comps = URLComponents(url: baseURL.appending(path: "/api/blob/\(id.urlPathEscaped)"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        let (data, _) = try await session.data(from: comps.url!)
        return data
    }
}

private extension String {
    var urlPathEscaped: String {
        addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? self
    }
}
