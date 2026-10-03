import CryptoKit
import Foundation

// 🤖 The home-server API client: WebAuthn ceremony begin/finish and the
// encrypted blob's GET/PUT. It speaks the same JSON wire the web pages do
// (base64url everywhere), so a native passkey ceremony's results — reshaped
// into WebAuthn JSON by HomeAuth — verify against the same go-webauthn server.
// This layer holds NO key material; the ceremony's PRF output and the derived
// DEK live in HomeCrypto / the caller.
public struct HomeClient {
    public let base: URL

    public init(base: URL = HomeBase.url) {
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
        HomeRemoval.heard(resp, token: token) // 🤖 removed in "Your devices"?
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
        HomeRemoval.heard(resp, token: token)
        if http.statusCode == 409 { return nil }
        try Self.ensureOK(resp, data)
        struct R: Decodable { let version: JSONValueString }
        return try JSONDecoder().decode(R.self, from: data).version.value
    }

    // ---- 🤖 device sessions (home/devicesessions.go) -------------------------------

    /// POST /api/device-session — bind this token to this device's tag, so
    /// removing the device elsewhere signs it out. True when bound.
    public func bindDeviceSession(token: String, tag: String) async -> Bool {
        var req = URLRequest(url: base.appending(path: "/api/device-session"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(["tag": tag])
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        HomeRemoval.heard(resp, token: token)
        return (resp as? HTTPURLResponse)?.statusCode == 204
    }

    /// POST /api/device-session/revoke — sign a removed device out (its
    /// revokeKey can only be derived with the DEK). Returns how many of its
    /// sessions went (0 = it never bound one — an older build).
    public func revokeDeviceSession(token: String, revokeKey: String) async throws -> Int {
        var req = URLRequest(url: base.appending(path: "/api/device-session/revoke"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["key": revokeKey])
        let (data, resp) = try await URLSession.shared.data(for: req)
        HomeRemoval.heard(resp, token: token)
        try Self.ensureOK(resp, data)
        struct R: Decodable { let revoked: Int? }
        return (try? JSONDecoder().decode(R.self, from: data))?.revoked ?? 0
    }

    // ---- 🤖 approval pushes (home/approvalpush.go) -----------------------------------

    /// POST /api/push/register — this device's APNs token, for "Approve a new
    /// device?" pushes. True when home took it.
    public func registerPush(token: String, apnsHex: String, sandbox: Bool) async -> Bool {
        var req = URLRequest(url: base.appending(path: "/api/push/register"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "kind": "apns", "device_token": apnsHex, "sandbox": sandbox,
        ])
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        HomeRemoval.heard(resp, token: token)
        return (resp as? HTTPURLResponse)?.statusCode == 204
    }

    /// POST /api/push/unregister — no more approval pushes to this device.
    public func unregisterPush(token: String) async {
        var req = URLRequest(url: base.appending(path: "/api/push/unregister"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5 // sign-out must not hang on it
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        _ = try? await URLSession.shared.data(for: req)
    }

    // ---- sign-in methods (anchors) -------------------------------------------

    /// One row of GET /api/anchors — a way into the account. The id is the
    /// opaque removal handle home already hands its own client (for siwa the
    /// HMAC-peppered sub hash — reverses to nothing); DEKSync stores and
    /// matches it verbatim.
    public struct AnchorEntry: Decodable {
        public let kind: String
        public let id: String

        public init(kind: String, id: String) {
            self.kind = kind
            self.id = id
        }
    }

    /// GET /api/anchors — every sign-in method on the account (link-token
    /// gated, like the blob).
    public func anchors(token: String) async throws -> [AnchorEntry] {
        var req = URLRequest(url: base.appending(path: "/api/anchors"))
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try Self.ensureOK(resp, data)
        struct R: Decodable { let anchors: [AnchorEntry]? }
        return try JSONDecoder().decode(R.self, from: data).anchors ?? []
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

    // ---- proof of work (hashcash) at creation --------------------------------

    /// The server's creation gate, when it runs one: find a nonce where
    /// SHA-256(challenge ":" nonce) clears `bits` leading zero bits. Mirrors
    /// home's pow.go and the web's solver; native CryptoKit grinds this in
    /// well under a second at production difficulty, so no progress UI —
    /// the create flow's own "building" moment covers it.
    struct PowChallenge: Decodable { let bits: Int; let challenge: String? }

    /// Fetch and solve the creation challenge; nil when the server runs no
    /// gate (bits 0 / older servers / endpoint missing — creation proceeds
    /// bare and the server decides, so old apps and new servers never wedge).
    func solveCreateChallenge(token: String) async -> (challenge: String, nonce: String)? {
        var req = URLRequest(url: base.appending(path: "/api/spaces/challenge"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let c = try? JSONDecoder().decode(PowChallenge.self, from: data),
              c.bits > 0, let challenge = c.challenge else { return nil }
        var n = 0
        while !Task.isCancelled {
            let nonce = String(n)
            if Self.powSolves(challenge: challenge, nonce: nonce, bits: c.bits) {
                return (challenge, nonce)
            }
            n += 1
        }
        return nil
    }

    static func powSolves(challenge: String, nonce: String, bits: Int) -> Bool {
        let digest = SHA256.hash(data: Data((challenge + ":" + nonce).utf8))
        return leadingZeroBits(Array(digest)) >= bits
    }

    static func leadingZeroBits(_ bytes: [UInt8]) -> Int {
        var bits = 0
        for b in bytes {
            if b == 0 { bits += 8; continue }
            var mask: UInt8 = 0x80
            while mask != 0 {
                if b & mask != 0 { return bits }
                bits += 1
                mask >>= 1
            }
        }
        return bits
    }

    /// POST /api/spaces — create a fresh instance. The call blocks while the
    /// box starts the instance, health-checks it, and confirms the PUBLIC path
    /// answers (~45s worst case), so the returned setup link works on first
    /// use. Auth is the home link token; create is additive, no ceremony
    /// proof — but it may carry a solved hashcash challenge (above).
    public func createSpace(token: String) async throws -> SpaceCreation {
        var req = URLRequest(url: base.appending(path: "/api/spaces"))
        req.httpMethod = "POST"
        req.timeoutInterval = 75 // home's own downstream budget is 45s
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let proof = await solveCreateChallenge(token: token) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(["challenge": proof.challenge, "nonce": proof.nonce])
        }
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

    // ---- the public price book ----------------------------------------------

    /// GET /api/pricebook — the public price book (no auth: prices are public)
    /// that Eleven's closing plans beat talks through (PlanBook). nil on any
    /// failure — the beat then says only its free-tier line. Capped short so
    /// a slow book never holds the conversation up (the web caps at 4s too).
    public func pricebook() async -> PlanBook.Book? {
        var req = URLRequest(url: base.appending(path: "/api/pricebook"))
        req.timeoutInterval = 4
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(PlanBook.Book.self, from: data)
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
