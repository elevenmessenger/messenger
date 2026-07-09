import Foundation

// 🤖 The home-server API client: WebAuthn ceremony begin/finish and the
// encrypted blob's GET/PUT. It speaks the same JSON wire the web pages do
// (base64url everywhere), so a native passkey ceremony's results — reshaped
// into WebAuthn JSON by HomeAuth — verify against the same go-webauthn server.
// This layer holds NO key material; the ceremony's PRF output and the derived
// DEK live in HomeCrypto / the caller.
public struct HomeClient {
    public let base: URL

    public init(base: URL = URL(string: "https://home.elevenmessenger.com")!) {
        self.base = base
    }

    // ---- ceremony options (only the fields the native ceremony needs) -------

    public struct BeginResponse: Decodable {
        public let session: String
        public let options: Options
        public struct Options: Decodable { public let publicKey: PublicKey }
        public struct PublicKey: Decodable {
            public let challenge: String            // base64url
            public let user: User?                  // register only
            public let rp: RP?
            public struct User: Decodable { public let id: String; public let name: String? }
            public struct RP: Decodable { public let id: String? }
        }
    }

    // ---- ceremony result ----------------------------------------------------

    public struct FinishResponse: Decodable {
        public let token: String
        public let proof: String?
        public let credential_id: String
    }

    public func registerBegin() async throws -> BeginResponse {
        try await getJSON("POST", "/api/register/begin")
    }

    public func loginBegin() async throws -> BeginResponse {
        try await getJSON("POST", "/api/login/begin")
    }

    /// Post an assembled WebAuthn credential JSON to finish a ceremony.
    public func finish(register: Bool, session: String, credentialJSON: Data) async throws -> FinishResponse {
        var comps = URLComponents(url: base.appending(path: register ? "/api/register/finish"
                                                                      : "/api/login/finish"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "session", value: session)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = credentialJSON
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        return try JSONDecoder().decode(FinishResponse.self, from: data)
    }

    // ---- the blob -----------------------------------------------------------

    public struct BlobFetch { public let bytes: Data; public let version: String }

    /// Returns the stored envelope + its version, or nil on 404 (no backup).
    public func fetchBlob(token: String) async throws -> BlobFetch? {
        var req = URLRequest(url: base.appending(path: "/api/blob"))
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw HomeClientError.network }
        if http.statusCode == 404 { return nil }
        try Self.ensureOK(resp, data)
        let version = (http.value(forHTTPHeaderField: "ETag") ?? "\"0\"")
            .replacingOccurrences(of: "\"", with: "")
        return BlobFetch(bytes: data, version: version)
    }

    /// Stores an envelope with optimistic concurrency; nil = 409 version race
    /// (caller re-fetches + retries), else the new version.
    public func putBlob(token: String, bytes: Data, ifMatch version: String) async throws -> String? {
        var req = URLRequest(url: base.appending(path: "/api/blob"))
        req.httpMethod = "PUT"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("\"\(version)\"", forHTTPHeaderField: "If-Match")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = bytes
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw HomeClientError.network }
        if http.statusCode == 409 { return nil }
        try Self.ensureOK(resp, data)
        struct R: Decodable { let version: JSONValueString }
        return try JSONDecoder().decode(R.self, from: data).version.value
    }

    // ---- space creation (the cloud provisioner, via home) -------------------

    /// GET /api/features — whether this home server offers space creation
    /// (a paired cloud provisioner). False on error/older servers, so callers
    /// simply don't show the affordance (the web hides its + the same way).
    public func features() async -> Bool {
        struct R: Decodable { let spaces: Bool? }
        guard let r: R = try? await getJSON("GET", "/api/features") else { return false }
        return r.spaces ?? false
    }

    public struct SpaceCreation: Decodable {
        public let host: String
        public let url: String
        public let setup_link: String
    }

    /// A create-space failure carrying the server's user-facing copy verbatim
    /// (quota, capacity, eligibility — home writes these for members).
    public struct SpaceCreateError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
        public init(message: String) { self.message = message }
    }

    /// POST /api/spaces — create a fresh instance. The call blocks while the
    /// box starts the instance, health-checks it, and confirms the PUBLIC path
    /// answers (~45s worst case), so the returned setup link works on first
    /// use. Auth is the home link token; create is additive, no ceremony proof.
    public func createSpace(token: String) async throws -> SpaceCreation {
        var req = URLRequest(url: base.appending(path: "/api/spaces"))
        req.httpMethod = "POST"
        req.timeoutInterval = 75 // home's own downstream budget is 45s
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw SpaceCreateError(message: "Couldn't reach Eleven — check your connection and try again.")
        }
        guard let http = resp as? HTTPURLResponse else {
            throw SpaceCreateError(message: "Couldn't reach Eleven — check your connection and try again.")
        }
        guard http.statusCode == 201 else {
            struct E: Decodable { let error: String?; let message: String? }
            let e = try? JSONDecoder().decode(E.self, from: data)
            throw SpaceCreateError(message: e?.message ?? e?.error
                ?? "Couldn't create a space (HTTP \(http.statusCode)).")
        }
        return try JSONDecoder().decode(SpaceCreation.self, from: data)
    }

    // ---- plumbing -----------------------------------------------------------

    private func getJSON<T: Decodable>(_ method: String, _ path: String) async throws -> T {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = method
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func ensureOK(_ resp: URLResponse, _ body: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw HomeClientError.network }
        guard (200..<300).contains(http.statusCode) else {
            throw HomeClientError.http(http.statusCode,
                                       String(data: body, encoding: .utf8) ?? "")
        }
    }
}

public enum HomeClientError: Error { case network, http(Int, String) }

// The server returns version as a JSON string; tolerate a number too.
struct JSONValueString: Decodable {
    let value: String
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let n = try? c.decode(Int.self) { value = String(n) }
        else { value = "0" }
    }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.urlQueryAllowed
        cs.remove(charactersIn: "&=?/")
        return cs
    }()
}
