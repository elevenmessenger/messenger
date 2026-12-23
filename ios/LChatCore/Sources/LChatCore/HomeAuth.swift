import AuthenticationServices
import Foundation

#if canImport(UIKit)
import UIKit
public typealias HomeAuthAnchor = UIWindow
#elseif canImport(AppKit)
import AppKit
public typealias HomeAuthAnchor = NSWindow
#endif

// 🤖 The native "Sign in with Eleven" passkey ceremony (AuthenticationServices,
// iOS 18 / macOS 15 for the PRF extension). It runs a discoverable login (or a
// registration for a first backup), evaluates the SAME PRF input the web uses,
// reshapes Apple's raw ceremony fields into the WebAuthn JSON the go-webauthn
// server verifies, and returns the link token + credential id + PRF output.
// It never sends the PRF output anywhere — that stays here for HomeCrypto.
@available(iOS 18.0, macOS 15.0, *)
public final class HomeAuth: NSObject {
    public struct Result {
        public let token: String
        public let proof: String?
        public let credentialID: String   // base64url
        public let prf: Data
    }

    private let client: HomeClient
    private let rpID: String
    private let anchor: HomeAuthAnchor
    private var continuation: CheckedContinuation<ASAuthorization, Error>?

    public init(client: HomeClient = HomeClient(),
                rpID: String = HomeBase.rpID,
                anchor: HomeAuthAnchor) {
        self.client = client
        self.rpID = rpID
        self.anchor = anchor
    }

    // ---- sign in (discoverable assertion) -----------------------------------

    #if DEBUG
    /// 🤖 A made-up passkey's answer, for the tests that sign in with one that
    /// can't open the list (`./tools/dev test locked`): "token/credential/prf".
    /// Never against the real home.
    nonisolated(unsafe) static var testAnswer = ProcessInfo.processInfo.environment["LCHAT_TEST_PASSKEY"]
    fileprivate static func answerForTest() -> Result? {
        guard HomeBase.url != HomeBase.production, let parts = testAnswer?.split(separator: "/", omittingEmptySubsequences: false).map(String.init),
              parts.count == 3, let prf = Data(base64urlEncoded: parts[2]) else { return nil }
        return Result(token: parts[0], proof: nil, credentialID: parts[1], prf: prf)
    }
    #endif

    public func signIn() async throws -> Result {
        #if DEBUG
        if let made = Self.answerForTest() { return made }
        #endif
        let begin = try await client.loginBegin()
        guard let challenge = Data(base64urlEncoded: begin.options.publicKey.challenge) else {
            throw HomeAuthError.badOptions
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        request.prf = ASAuthorizationPublicKeyCredentialPRFAssertionInput.inputValues(.init(saltInput1: HomeCrypto.prfEvalInput))

        let auth = try await run(request)
        guard let cred = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            throw HomeAuthError.wrongCredential
        }
        // Apple's Swift overlay hands the PRF output back as a SymmetricKey; its
        // raw bytes are exactly what the web feeds HKDF, so byte-compat holds.
        let prf = (cred.prf?.first).map { $0.withUnsafeBytes { Data($0) } }

        let json = try Self.assertionJSON(cred)
        let fin = try await client.finish(register: false, session: begin.session, credentialJSON: json)
        // 🤖 A key that signs in but can't unlock (no PRF — many third-party
        // managers): signed in is still signed in. Finish the ceremony and
        // hand the session back, so the caller lands it sealed (approve from
        // a device, or a phrase) instead of a dead end — the web's E/F rule.
        guard let prf else {
            throw HomeAuthError.signedInWithoutPRF(token: fin.token, proof: fin.proof)
        }
        return Result(token: fin.token, proof: fin.proof,
                      credentialID: fin.credential_id, prf: prf)
    }

    // ---- register a first backup (attestation) ------------------------------

    public func register() async throws -> Result {
        let begin = try await client.registerBegin()
        guard let challenge = Data(base64urlEncoded: begin.options.publicKey.challenge),
              let userIDB64 = begin.options.publicKey.user?.id,
              let userID = Data(base64urlEncoded: userIDB64) else {
            throw HomeAuthError.badOptions
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
        let request = provider.createCredentialRegistrationRequest(
            challenge: challenge, name: "Eleven", userID: userID)
        request.prf = ASAuthorizationPublicKeyCredentialPRFRegistrationInput.inputValues(
            .init(saltInput1: HomeCrypto.prfEvalInput))

        let auth = try await run(request)
        guard let cred = auth.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
            throw HomeAuthError.wrongCredential
        }
        let json = try Self.registrationJSON(cred)
        let fin = try await client.finish(register: true, session: begin.session, credentialJSON: json)

        // Most authenticators evaluate PRF at create time; if not, one assertion
        // with the same input recovers it (mirrors backup-core.js runRegister).
        var prf = cred.prf?.first.map { $0.withUnsafeBytes { Data($0) } }
        if prf == nil {
            prf = try await prfViaAssertion(credentialID: cred.credentialID)
        }
        guard let prf else { throw HomeAuthError.noPRF }
        return Result(token: fin.token, proof: fin.proof,
                      credentialID: fin.credential_id, prf: prf)
    }

    /// One use of a saved key that signs nobody in: a challenge made here, that
    /// home never sees. nil: it can't unlock.
    fileprivate func prfViaAssertion(credentialID: Data) async throws -> Data? {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpID)
        var localChallenge = Data(count: 32)
        localChallenge.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let request = provider.createCredentialAssertionRequest(challenge: localChallenge)
        request.allowedCredentials = [
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: credentialID)]
        request.prf = ASAuthorizationPublicKeyCredentialPRFAssertionInput.inputValues(.init(saltInput1: HomeCrypto.prfEvalInput))
        let auth = try await run(request)
        guard let key = (auth.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion)?
            .prf?.first else { return nil }
        return key.withUnsafeBytes { Data($0) }
    }

    // ---- WebAuthn JSON assembly (go-webauthn wire) --------------------------

    private static func registrationJSON(_ c: ASAuthorizationPlatformPublicKeyCredentialRegistration) throws -> Data {
        let id = c.credentialID.base64urlEncodedString()
        var response: [String: Any] = [
            "clientDataJSON": c.rawClientDataJSON.base64urlEncodedString(),
        ]
        if let att = c.rawAttestationObject {
            response["attestationObject"] = att.base64urlEncodedString()
        }
        return try JSONSerialization.data(withJSONObject: [
            "id": id, "rawId": id, "type": "public-key",
            "clientExtensionResults": [String: Any](),
            "response": response,
        ])
    }

    private static func assertionJSON(_ c: ASAuthorizationPlatformPublicKeyCredentialAssertion) throws -> Data {
        let id = c.credentialID.base64urlEncodedString()
        var response: [String: Any] = [
            "clientDataJSON": c.rawClientDataJSON.base64urlEncodedString(),
            "authenticatorData": c.rawAuthenticatorData.base64urlEncodedString(),
            "signature": c.signature.base64urlEncodedString(),
        ]
        if !c.userID.isEmpty { response["userHandle"] = c.userID.base64urlEncodedString() }
        return try JSONSerialization.data(withJSONObject: [
            "id": id, "rawId": id, "type": "public-key",
            "clientExtensionResults": [String: Any](),
            "response": response,
        ])
    }

    // ---- controller driving -------------------------------------------------

    private func run(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }
}

@available(iOS 18.0, macOS 15.0, *)
extension HomeAuth: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    public func authorizationController(controller: ASAuthorizationController,
                                        didCompleteWithAuthorization authorization: ASAuthorization) {
        continuation?.resume(returning: authorization)
        continuation = nil
    }

    public func authorizationController(controller: ASAuthorizationController,
                                        didCompleteWithError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }

    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor
    }
}

/// 🤖 One saved key, asked for what it derives here ("Fix this", KeyFixView).
enum SavedKey {
    /// Whether this app may ask at all. A Mac app may only when it's signed for
    /// our web address, and the one people download isn't yet (AS 1004): its
    /// sign-in goes through the browser instead.
    static var canAsk: Bool {
        guard #available(iOS 18.0, macOS 15.0, *) else { return false }
        #if DEBUG
        if HomeAuth.testAnswer != nil { return true }
        #endif
        return signedForIt
    }
    private static let signedForIt: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let domains = SecTaskCopyValueForEntitlement(task, "com.apple.developer.associated-domains" as CFString, nil) as? [String]
        else { return false }
        return domains.contains { $0.hasPrefix("webcredentials:") }
        #else
        return true
        #endif
    }()

    /// What it derives, nil for one that can't unlock. Putting the sheet away
    /// is a CancellationError.
    @MainActor
    static func answer(credentialID: String, anchor: HomeAuthAnchor?) async throws -> Data? {
        guard #available(iOS 18.0, macOS 15.0, *), let anchor, let id = Data(base64urlEncoded: credentialID) else {
            throw HomeAuthError.badOptions
        }
        #if DEBUG
        if let made = HomeAuth.answerForTest() { return made.prf.isEmpty ? nil : made.prf }
        #endif
        do {
            return try await HomeAuth(anchor: anchor).prfViaAssertion(credentialID: id)
        } catch let e as ASAuthorizationError where e.code == .canceled {
            throw CancellationError()
        }
    }
}

public enum HomeAuthError: Error {
    case badOptions, wrongCredential, noPRF
    /// 🤖 The login ceremony finished (a session exists) but the key returned
    /// no PRF, so it can't open the vault: land it like an identity door.
    case signedInWithoutPRF(token: String, proof: String?)
}
