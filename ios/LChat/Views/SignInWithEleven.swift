import AuthenticationServices
import Combine
import CryptoKit
import LChatCore
import SwiftUI
import UIKit

// 🤖 "Sign in with Eleven" — the first-run doors. Three ways in, all against
// the same home server: Sign in with Apple (the iOS lead), an emailed 6-digit
// code, and the passkey ceremony (demoted to a quiet text button; the
// last-used door is promoted, the web's #1112 rule). The ceremony + crypto
// live in LChatCore (HomeAuth / HomeAnchorAuth / HomeVault / HomeCrypto);
// this file is the iOS presentation plus the orchestration that turns a
// restored vault into SavedInstances. The app still targets iOS 17 — the PRF
// ceremony (iOS 18) is runtime-gated, so iOS 17 members keep the app and
// simply don't get this feature (the affordances hide below 18).
//
// The identity-vs-key split holds natively exactly as on the web: an Apple or
// email sign-in proves who you are and yields a session token, but only a
// passkey's PRF can derive the key that opens the backup — an anchor sign-in
// against an account with a sealed backup lands signed in with the passkey
// door promoted to "unlock".
//
// 🤖 Since the device-held key (docs/accounts-and-recovery.md), the DEVICE
// holds the key: a fresh account's DEK is minted here and wrapped to this
// device's own key, and a sealed landing leads with "Approve from a device
// you already use" — the passkey is an optional extra way to unlock.
//
// The PRF output never leaves the device: HomeAuth returns it, HomeVault derives
// the unwrap key from it in memory, and it's dropped when this model deallocates.

@MainActor
final class HomeSignInModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working           // a sign-in sheet / verify round trip is in flight
        case syncing           // authenticated; fetching + restoring the backup
        case restored(Int)     // servers added to this device
        case emptyBackup       // signed in; the account holds no servers yet
        case backedUp(Int)     // N servers sealed into a (new or empty) backup
        case sealed            // anchor sign-in landed; the backup opens only under a passkey
        case failed(String)
        // No "noPasskey" case: the API can't distinguish "no passkey existed"
        // from a cancelled sheet (both surface as .canceled), so the guidance
        // lives as static idle copy on the first-run screen instead.

        var busy: Bool { self == .working || self == .syncing }
        /// A landed sign-in through any door — what folds the email door away.
        var signedIn: Bool {
            switch self {
            case .restored, .emptyBackup, .backedUp, .sealed: return true
            default: return false
            }
        }
    }

    /// Which door signed in — the #1112 last-used marker, mirrored natively
    /// under the web's key name so the rule reads across: the last-used
    /// method leads the doors next time (a future "Sign-in options" surface
    /// reads the same marker).
    enum SignInMethod: String { case passkey, apple, email, google, microsoft, github, phrase }
    static let lastSignInKey = "home_last_signin"
    static var lastSignIn: SignInMethod? {
        UserDefaults.standard.string(forKey: lastSignInKey).flatMap(SignInMethod.init(rawValue:))
    }
    @Published private(set) var phase: Phase = .idle
    /// Whether a home session exists on this device — @Published so EVERY
    /// surface (first-run, space switcher) reacts to a sign-in made on any of them.
    /// A stale one-shot copy here once left "Back up this device" visible
    /// after sign-in, a path to accidentally minting a second account.
    @Published private(set) var sessionExists = HomeSessionStore.load() != nil
    /// True when the stored session is an anchor's (Apple / email): signed
    /// in, but no DEK — the vault stays sealed until a passkey unlocks it.
    /// SESSION state, deliberately not phase: the sealed landing must hold
    /// steady through a ceremony's transient phases (.working after the tap,
    /// .idle after a cancelled sheet) instead of bouncing to the doors.
    @Published private(set) var sessionSealed = HomeSessionStore.load().map { $0.dek == nil } ?? false
    /// 🤖 This device was removed in "Your devices" (HomeRemoval) and signed
    /// out of Eleven — the spaces home says so until the next sign-in.
    @Published private(set) var removedNotice = HomeRemoval.wasRemoved

    /// 🤖 Approve from a device you already use — the sealed landing's lead
    /// unlock (LChatCore ApprovalRequester; the exchange + threat analysis
    /// are docs/accounts-and-recovery.md § Approve from another device). The
    /// verified DEK comes back through adoptApproved, the same session seam
    /// every other unlock uses.
    private(set) lazy var approval = ApprovalRequester { [weak self] dek in
        try await self?.adoptApproved(dek)
    }
    /// Where an approved unlock restores to — set when the person asks.
    private weak var approvalApp: AppState?
    private var sessionWatch: AnyCancellable?

    init() {
        // Sync changes the stored session quietly too (a fresh vault's first
        // write, a demotion to sealed when another device's vault won) —
        // follow it so every surface shows the true state.
        sessionWatch = NotificationCenter.default.publisher(for: HomeSessionStore.didChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.reloadSessionFlags() } }
        refreshSealedOptions()
    }

    private func reloadSessionFlags() {
        let session = HomeSessionStore.load()
        sessionExists = session != nil
        sessionSealed = session.map { $0.dek == nil } ?? false
        removedNotice = HomeRemoval.wasRemoved
        refreshSealedOptions()
    }

    /// 🤖 What the sealed landing offers besides approving from a device: a
    /// phrase wrap (decision 4 — "Use a secure phrase" shows only when the
    /// account has one; home's anchors listing AND the vault's wrap agree).
    @Published private(set) var sealedPhrase = false

    /// The in-flight read — every session change starts a new one, and an
    /// older answer (for an account since signed out of) must never land last.
    private var sealedOptionsTask: Task<Void, Never>?

    func refreshSealedOptions() {
        sealedOptionsTask?.cancel()
        guard sessionSealed, let token = HomeSessionStore.load()?.token else {
            sealedOptionsTask = nil
            sealedPhrase = false
            return
        }
        sealedOptionsTask = Task {
            let options = await HomeSync.sealedOptions(token: token)
            guard !Task.isCancelled else { return }
            sealedPhrase = options.phrase
        }
    }

    // ---- 🤖 phrase sign-in (LChatCore Phrase / HomePhrase) -------------------

    /// A meaningful arrival earns a beat: the field's "Unlocking your
    /// spaces…" reads before the landing replaces it (home.js PHRASE_BEAT_MS).
    private static let phraseBeat: Duration = .milliseconds(900)

    /// The door (A, D): sign in with the phrase, then open the saved spaces
    /// with its wrap — the same landing every other door gets. Throws the
    /// PhraseError the entry field turns into its inline line.
    func signInWithPhrase(_ canonical: String, into app: AppState) async throws {
        let floor = Task { try? await Task.sleep(for: Self.phraseBeat) }
        let keys = try await HomeSync.derivePhrase(canonical)
        let fin = try await HomeClient().phraseLogin(keys)
        HomeCeremonyProof.note(fin.proof)
        phase = .syncing
        // The phrase's own wrap first; a phrase wrap can't be forged without
        // the phrase, so the DEK is trusted like a passkey's.
        if let fetch = try? await HomeClient().fetchBlob(token: fin.token),
           let opened = Phrase.open(fetch.bytes, keys: keys) {
            HomeDeviceKey.trust(opened.dek)
            await floor.value
            adopt(HomeSession(token: fin.token, credentialID: "", dek: opened.dek), method: .phrase)
            phase = mergeVault(opened.contents, into: app)
            return
        }
        // Signed in, but this phrase holds no wrap here: land it like an
        // identity door (this device's own wrap, a fresh vault, or sealed).
        await floor.value
        phase = await finishAnchor(HomeClient.AnchorFinish(token: fin.token, proof: fin.proof, created: false),
                                   method: .phrase, into: app)
    }

    /// The sealed landing's phrase (F): open THIS account's stored vault with
    /// it — no phrase ceremony; the wrap opening is the check.
    func unlockWithPhrase(_ canonical: String, into app: AppState) async throws {
        guard let token = HomeSessionStore.load()?.token else { throw PhraseError.failed(0, "") }
        let floor = Task { try? await Task.sleep(for: Self.phraseBeat) }
        let keys = try await HomeSync.derivePhrase(canonical)
        let opened = try await HomeSync.unlockWithPhrase(keys, token: token)
        await floor.value
        adopt(HomeSession(token: token, credentialID: "", dek: opened.dek), method: nil)
        phase = mergeVault(opened.contents, into: app)
    }

    /// The confirm step's doors on iPhone: the passkey sheet from the key
    /// window, Apple's own native sheet.
    var phraseDoors: PhraseConfirmDoors {
        PhraseConfirmDoors(passkeyAnchor: { Self.keyWindow() }, apple: .native)
    }

    /// The sealed landing's "Approve from a device you already use".
    func askForApproval(into app: AppState) {
        approvalApp = app
        Task { await approval.start() }
    }

    /// An approved hand-over: the DEK must open the account's vault as it
    /// stands (HomeSync.openHandedOver), then it's adopted like any unlock —
    /// the vault-wins merge, the device-only spaces pushed up, and this
    /// device's own wrap added so it never has to ask again.
    private func adoptApproved(_ dek: SymmetricKey) async throws {
        guard let token = HomeSessionStore.load()?.token, let app = approvalApp else {
            throw HomeClientError.network
        }
        let contents = try await HomeSync.openHandedOver(dek: dek, token: token)
        adopt(HomeSession(token: token, credentialID: "", dek: dek), method: nil)
        phase = mergeVault(contents, into: app)
    }

    /// Run the discoverable passkey ceremony and restore whatever servers the
    /// backup holds onto this device (adding them to `app`).
    func signIn(into app: AppState) async {
        guard let anchor = Self.keyWindow() else {
            phase = .failed("Couldn't find a window to sign in from.")
            return
        }
        guard #available(iOS 18.0, *) else {
            phase = .failed("Sign in with Eleven needs iOS 18.")
            return
        }
        phase = .working
        do {
            let result = try await HomeAuth(anchor: anchor).signIn()
            HomeCeremonyProof.note(result.proof)
            phase = .syncing // the sheet is down; the blob fetch + restore runs
            phase = try await restore(result, into: app)
        } catch HomeAuthError.signedInWithoutPRF(let token, let proof) {
            // 🤖 A key that signs in but can't unlock (no PRF): signed in is
            // still signed in — land it like an identity door (this device's
            // own wrap, or the sealed landing: approve, or a phrase).
            HomeCeremonyProof.note(proof)
            phase = .syncing
            phase = await finishAnchor(HomeClient.AnchorFinish(token: token, proof: proof, created: false),
                                       method: .passkey, into: app)
        } catch let e as ASAuthorizationError {
            // The user backed out of the system sheet — quietly return to the
            // first-run choices rather than showing an error. Everything else
            // surfaces VERBATIM (code included): "failed silently" cost us a
            // debugging round on the very first device run.
            phase = e.code == .canceled ? .idle
                : .failed("\(e.localizedDescription) (AS \(e.code.rawValue))")
        } catch is CryptoKitError {
            // The ceremony ran but the PRF-derived key didn't open the vault —
            // in practice a third-party provider (1Password) answered with a
            // different passkey, or returned a PRF the DEK wasn't wrapped for.
            phase = .failed("That sign-in couldn't unlock your spaces. If you're offered a choice, pick the Apple Passwords option (Face ID).")
        } catch {
            phase = .failed((error as? HomeClientError).map(Self.message) ?? error.localizedDescription)
        }
    }

    /// Re-read the Keychain session (the dev reset wipes it out from under the
    /// model) and drop any terminal status back to the idle pitch.
    func refreshSession() {
        let session = HomeSessionStore.load()
        sessionExists = session != nil
        sessionSealed = session.map { $0.dek == nil } ?? false
        phase = .idle
    }

    /// The wrong-door escape on the first-run screen: drop ONLY the home
    /// session — nothing has been restored to this device — and bring the
    /// doors back for a sign-in that landed on the wrong account.
    func switchAccount() {
        HomeSessionStore.clear()
        sessionExists = false
        sessionSealed = false
        phase = .idle
    }

    /// Session adoption — the ONE seam every door funnels a finished sign-in
    /// through (passkey ceremony finish, Apple verify, email verify): the
    /// same Keychain write, the published flag every surface watches, and
    /// the last-used marker the first-run doors re-order by. 🤖 The ceremony
    /// proof each door returns goes to HomeCeremonyProof (memory only, five
    /// minutes) — making a phrase spends one; it is never stored.
    private func adopt(_ session: HomeSession, method: SignInMethod?) {
        HomeSessionStore.save(session)
        sessionExists = true
        sessionSealed = session.dek == nil
        if let method { UserDefaults.standard.set(method.rawValue, forKey: Self.lastSignInKey) }
        // The DEK-sync write-gate (#1089, flag-gated): a DEK-holding session
        // on a SiwA-anchored account adds/refreshes the synchronizable item.
        Task { await DEKSync.writeIfEligible() }
        // 🤖 Every unlock is a moment to add this device's own wrap + label
        // to the vault (HomeDeviceSync) — so the web lists this app under
        // "Your devices" and the account is never keyless. Quiet, best effort.
        // 🤖 A passkey ceremony or an approval from another device (method
        // nil) is a person unlocking HERE — the only kind that may bring back
        // a device removed in "Your devices" (HomeDeviceRemoval).
        if session.dek != nil, session.fresh != true {
            let explicit = method == nil || method == .passkey || method == .phrase
            Task { await HomeSync.ensureDeviceWrap(session: session, explicit: explicit) }
        }
        // Signed in again: the "this device was removed" note has done its job.
        HomeRemoval.clearNotice()
    }

    // (No partial sign-out exists: with a passkey there's nothing to be half
    // signed-out OF — Sign out is the full local reset, owned by RootView's
    // onSignOut so nav state folds with it. The passkey itself is untouched.)

    /// Mint a NEW Eleven passkey and seal this device's servers into a fresh
    /// backup. Deliberately a separate act from Sign in (home has no account
    /// discovery — registering always creates a new anonymous account, so it
    /// must never ride the sign-in button; the web dropped exactly that
    /// fallback in #323). The PRF output is used in-memory and dropped.
    func backUp(into app: AppState) async {
        // Registering ALWAYS creates a new anonymous account — with a session
        // already on this device that would orphan the real backup (all future
        // syncs would go to the fresh empty one). Refuse outright.
        guard !sessionExists, HomeSessionStore.load() == nil else {
            phase = .failed("This device is already signed in to Eleven.")
            return
        }
        guard let anchor = Self.keyWindow() else {
            phase = .failed("Couldn't find a window to sign in from.")
            return
        }
        guard #available(iOS 18.0, *) else {
            phase = .failed("Backing up to Eleven needs iOS 18.")
            return
        }
        phase = .working
        do {
            let result = try await HomeAuth(anchor: anchor).register()
            HomeCeremonyProof.note(result.proof)
            let contents = HomeVault.Contents(v: 1, servers: Self.vaultServers(from: app.instances))
            let sealed = try HomeVault.sealFresh(contents, credentialID: result.credentialID,
                                                 prf: result.prf)
            // If-Match "0" claims "no blob yet" — a fresh account always has none.
            guard try await HomeClient().putBlob(token: result.token, bytes: sealed.bytes,
                                                 ifMatch: "0") != nil else {
                phase = .failed("Couldn't save your spaces — try again.")
                return
            }
            adopt(HomeSession(token: result.token, credentialID: result.credentialID,
                              dek: sealed.dek), method: .passkey)
            phase = .backedUp(app.instances.count)
        } catch let e as ASAuthorizationError {
            phase = e.code == .canceled ? .idle
                : .failed("\(e.localizedDescription) (AS \(e.code.rawValue))")
        } catch {
            phase = .failed((error as? HomeClientError).map(Self.message) ?? error.localizedDescription)
        }
    }

    // ---- the Apple door (issue #1112; server: home/siwa.go) -----------------

    /// The nonce minted for the sheet currently up — the SAME string rides
    /// the Apple request and the verify body (home compares the identity
    /// token's nonce claim against it verbatim).
    private var appleNonce: String?

    /// SignInWithAppleButton's request half. NO scopes — we want no name and
    /// no email (the account stays anonymous; home only needs the token's
    /// subject) — plus the fresh nonce binding this sheet to our verify.
    func prepareApple(_ request: ASAuthorizationAppleIDRequest) {
        let nonce = HomeAnchorAuth.mintNonce()
        appleNonce = nonce
        request.nonce = nonce
        phase = .working
    }

    /// SignInWithAppleButton's completion half: verify the identity token
    /// against home, then adopt the session through the same seam as a
    /// passkey ceremony finish.
    func handleApple(_ result: Result<ASAuthorization, Error>, into app: AppState) async {
        let nonce = appleNonce
        appleNonce = nil
        switch result {
        case .success(let auth):
            guard let nonce,
                  let cred = auth.credential as? ASAuthorizationAppleIDCredential,
                  let idToken = HomeAnchorAuth.identityToken(from: cred) else {
                phase = .failed("Apple didn't return a usable sign-in — try again.")
                return
            }
            do {
                let fin = try await HomeClient().siwaVerify(identityToken: idToken, nonce: nonce)
                HomeCeremonyProof.note(fin.proof)
                // The DEK-sync use-gate (#1089, flag-gated): the assertion
                // that just verified is exactly the "fresh SiwA assertion"
                // the synced item's release requires. When the iCloud-synced
                // DEK is here AND belongs to this account's vault, this
                // Apple sign-in opens the spaces outright — no passkey. Any
                // failure falls through to the sealed/empty landing as today.
                if let released = await DEKSync.release(token: fin.token) {
                    phase = .syncing
                    adopt(released.session, method: .apple)
                    phase = mergeVault(released.contents, into: app)
                } else {
                    phase = await finishAnchor(fin, method: .apple, into: app)
                }
            } catch {
                phase = .failed(Self.anchorMessage(error))
            }
        case .failure(let error):
            // Backing out of Apple's sheet is a choice, not an error — the
            // same quiet return as the passkey path's cancel.
            if let e = error as? ASAuthorizationError, e.code == .canceled {
                phase = .idle
            } else {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    // ---- the email door (issue #1091; server: home/email.go) ----------------

    /// Step one: send the code. True advances the door to the code step. The
    /// spin floor mirrors the web's (~900ms): an instant send reads as a
    /// glitch — and the server's 200 is the same known-or-not, so success
    /// only ever means "sent".
    func requestEmailCode(email: String) async -> Bool {
        phase = .working
        let floor = Task { try? await Task.sleep(for: .seconds(0.9)) }
        do {
            try await HomeClient().emailRequest(email: email)
            await floor.value
            phase = .idle
            return true
        } catch {
            floor.cancel() // errors show immediately, like the web
            phase = .failed(Self.anchorMessage(error))
            return false
        }
    }

    /// Step two: redeem the code and adopt the session — the same seam as
    /// every other door. The floor is a touch longer than send's (the web's
    /// 1.2s): a landing that swaps in instantly never registers.
    func verifyEmailCode(email: String, code: String, into app: AppState) async {
        phase = .working
        let floor = Task { try? await Task.sleep(for: .seconds(1.2)) }
        do {
            let fin = try await HomeClient().emailVerify(email: email, code: code)
            await floor.value
            phase = await finishAnchor(fin, method: .email, into: app)
        } catch {
            floor.cancel()
            phase = .failed(Self.anchorMessage(error))
        }
    }

    // ---- the web-flow doors: Google / Microsoft / GitHub (home/oidc.go) -----

    /// Which of the web-flow doors this home server has lit, plus GitHub's
    /// per-instance client id — fetched once when the doors show. Nil (not
    /// yet fetched / older server) just means those doors don't render.
    @Published private(set) var oidcDoors: HomeClient.SigninDoors?

    /// The in-flight browser session — retained on the model, or the system
    /// tears it down mid-flow.
    private var webAuth: ASWebAuthenticationSession?
    private let webAuthPresenter = WebAuthPresenter()

    func refreshDoors() async {
        oidcDoors = await HomeClient().signinDoors()
    }

    /// One browser round trip: authorize URL → home's /oidc/return
    /// trampoline → elevenmessenger://home-oidc, handed back in-process by
    /// the session (no Launch Services, no onOpenURL) → verify → the same
    /// anchor landing as Apple and email. The state must not be
    /// "web."-prefixed — that routes the trampoline to the web page.
    func signInWithOidc(_ door: OIDCDoor, into app: AppState) async {
        phase = .working
        let state = "ios." + HomeAnchorAuth.mintNonce()
        let nonce = HomeAnchorAuth.mintNonce()
        guard let url = HomeOIDCAuth.authorizeURL(door, base: HomeBase.url, state: state,
                                                  nonce: nonce,
                                                  githubClientID: oidcDoors?.githubClientID) else {
            phase = .failed("\(door.display) sign-in isn't available right now.")
            return
        }
        do {
            let cb = try await runWebAuth(url: url)
            guard let parsed = HomeOIDCAuth.callback(cb, state: state) else {
                phase = .failed("That sign-in didn't complete — try again.")
                return
            }
            let fin: HomeClient.AnchorFinish
            if door == .github, let code = parsed.code {
                fin = try await HomeClient().githubVerify(code: code)
            } else if let idToken = parsed.idToken {
                fin = try await HomeClient().oidcVerify(provider: door.rawValue,
                                                        identityToken: idToken, nonce: nonce)
            } else {
                phase = .failed("That sign-in didn't complete — try again.")
                return
            }
            phase = await finishAnchor(fin, method: SignInMethod(rawValue: door.rawValue) ?? .email, into: app)
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // Closing the browser sheet is a choice, not an error — the same
            // quiet return as Apple's cancel.
            phase = .idle
        } catch {
            phase = .failed(Self.anchorMessage(error))
        }
    }

    private func runWebAuth(url: URL) async throws -> URL {
        defer { webAuth = nil }
        return try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(
                url: url, callbackURLScheme: HomeOIDCAuth.callbackScheme) { cb, err in
                if let cb {
                    cont.resume(returning: cb)
                } else {
                    cont.resume(throwing: err ?? HomeClientError.network)
                }
            }
            // Share the system browser's cookies: an already-signed-in
            // Google/Microsoft/GitHub user gets a one-tap consent — the same
            // choice the Mac SiwA web flow makes.
            session.prefersEphemeralWebBrowserSession = false
            session.presentationContextProvider = webAuthPresenter
            webAuth = session
            // A failed start never calls the completion handler — resuming
            // here keeps the continuation (and the whole doors screen, which
            // gates on phase.busy) from wedging forever. Same guard as the
            // Mac's runWebAuth.
            if !session.start() {
                cont.resume(throwing: ASWebAuthenticationSessionError(.presentationContextInvalid))
            }
        }
    }

    /// An anchor's landing (🤖 the device-held key — HomeSync.landAnchor):
    /// an Apple/email/OIDC sign-in proves who you are; THIS DEVICE holds the
    /// key. A fresh or vault-less account mints its DEK here (the first space
    /// save writes the vault, wrapped to this device); a vault this device
    /// already has a wrap in opens silently; any other vault lands sealed,
    /// with approve-from-a-device (or a passkey) as the unlock.
    private func finishAnchor(_ fin: HomeClient.AnchorFinish, method: SignInMethod,
                              into app: AppState) async -> Phase {
        HomeCeremonyProof.note(fin.proof) // 🤖 kept for adding a way in (a phrase)
        let landing: HomeSync.AnchorLanding
        do {
            landing = try await HomeSync.landAnchor(token: fin.token, created: fin.created == true)
        } catch {
            // Signed in either way — the peek only picks the pitch.
            adopt(HomeSession(token: fin.token), method: method)
            return .failed("Signed in, but Eleven couldn't be reached to check your spaces — try again in a moment.")
        }
        adopt(landing.session, method: method)
        switch landing {
        case .fresh:
            // Spaces joined on this device before signing in become the
            // account's first vault now (HomeSync.push writes it).
            HomeSync.pushSoon(instances: app.instances)
            return .emptyBackup
        case .tokenOnly:
            return .emptyBackup
        case .sealed:
            return .sealed
        case .unlocked(_, let contents):
            return mergeVault(contents, into: app)
        }
    }

    /// Anchor errors surface the server's own member-facing copy ("that code
    /// didn't work") when there is one; transport failures get the standing
    /// network line.
    private static func anchorMessage(_ error: Error) -> String {
        if case HomeClientError.http(_, let body) = error {
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.count <= 120 { return text }
        }
        if let e = error as? HomeClientError { return message(e) }
        return error.localizedDescription
    }

    /// Fetch + open the backup and merge it into this device — the VAULT wins
    /// on sign-in (its stars, names and order apply to servers the device
    /// already has; missing ones are added). Only then does the device push,
    /// so the write-back can't wipe state other devices stored — the exact
    /// data-loss the first cut had. Returns the resulting phase.
    @available(iOS 18.0, *)
    private func restore(_ result: HomeAuth.Result, into app: AppState) async throws -> Phase {
        guard let fetch = try await HomeClient().fetchBlob(token: result.token) else {
            // Authenticated, but the account holds no blob (a backUp whose PUT
            // failed after register, or a web-deleted backup). With the PRF in
            // hand this is recoverable RIGHT NOW: seal the device's servers
            // into a first envelope for this passkey. Bailing here was a
            // permanent dead-end — no session saved, and routine sync can't
            // create a blob (it never holds the PRF).
            let contents = HomeVault.Contents(v: 1, servers: Self.vaultServers(from: app.instances))
            let sealed = try HomeVault.sealFresh(contents, credentialID: result.credentialID,
                                                 prf: result.prf)
            guard try await HomeClient().putBlob(token: result.token, bytes: sealed.bytes,
                                                 ifMatch: "0") != nil else {
                return .failed("Couldn't save your spaces — try again.")
            }
            adopt(HomeSession(token: result.token, credentialID: result.credentialID,
                              dek: sealed.dek), method: .passkey)
            return app.instances.isEmpty ? .emptyBackup : .backedUp(app.instances.count)
        }
        guard let opened = try HomeVault.open(fetch.bytes,
                                              credentialID: result.credentialID,
                                              prf: result.prf) else {
            return .failed("That sign-in doesn't unlock these spaces.")
        }
        // Keep the session (link token + DEK, Keychain) so stars/reorders sync
        // to home from now on without another Face ID. The PRF output itself is
        // NOT stored — the DEK is all sync needs.
        adopt(HomeSession(token: result.token, credentialID: result.credentialID,
                          dek: opened.dek), method: .passkey)
        return mergeVault(opened.contents, into: app)
    }

    /// An OPENED vault landing on this device — the vault-wins merge every
    /// unlocked sign-in shares (the passkey restore above, and the Apple door
    /// when the synced DEK releases). Caller adopts the session first.
    private func mergeVault(_ contents: HomeVault.Contents, into app: AppState) -> Phase {
        // Removals made on the home page win over stale device copies — apply
        // their tombstones before anything flows back up.
        app.dropTombstoned(contents.removed)
        var added = 0
        for server in contents.servers {   // array order is the master order
            // A credential-less entry (a space saved by URL alone on the home
            // page) can't be signed into from here — skip it; it stays in the
            // vault untouched.
            guard let creds = server.credentials,
                  !app.instances.contains(where: { $0.origin == server.url }) else { continue }
            app.add(SavedInstance(
                origin: server.url,
                deviceToken: creds.token,
                screenName: creds.name ?? server.name ?? "",
                userPub: creds.userPub,
                userPriv: creds.userPriv,
                groupName: server.name ?? "",
                starred: server.isStarred ? true : nil,
                archived: server.isArchived ? true : nil, userPqPriv: creds.userPqPriv
            ))
            added += 1
        }
        // Vault wins for servers on BOTH sides: its stars/names/order apply to
        // the device before anything flows back.
        app.applyVault(contents.servers.map {
            (url: $0.url, starred: $0.isStarred, archived: $0.isArchived, name: $0.name)
        })
        // Device-only servers (joined before signing in) flow back up, so home
        // matches the device from the very first sign-in.
        HomeSync.pushSoon(instances: app.instances)
        return added > 0 ? .restored(added) : .emptyBackup
    }

    /// The device's servers as vault entries (used for a first backup).
    static func vaultServers(from instances: [SavedInstance]) -> [HomeVault.Server] {
        instances.map { inst in
            HomeVault.Server(
                url: inst.origin,
                name: inst.groupName.isEmpty ? nil : inst.groupName,
                starred: inst.isStarred ? true : nil,
                archived: inst.isArchived ? true : nil,
                credentials: .init(token: inst.deviceToken, userPub: inst.userPub,
                                   userPriv: inst.userPriv, name: inst.screenName, userPqPriv: inst.userPqPriv))
        }
    }

    private static func message(_ e: HomeClientError) -> String {
        switch e {
        case .network: return "Couldn't reach Eleven. Check your connection and try again."
        case .http(let code, _): return "Eleven turned that down (\(code)). Try again in a moment."
        }
    }

    // The key window backs the ASAuthorizationController's presentation anchor.
    fileprivate static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
    }
}

// The web-auth sheet's presentation anchor — the app's first ASWebAuthentication-
// Session (the Mac has its own in MacHomeSignIn).
private final class WebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        HomeSignInModel.keyWindow() ?? ASPresentationAnchor()
    }
}

// The first-run screen: the doors. Apple leads on iOS (the platform default),
// email beneath it, and the passkey path demoted to a quiet text button — with
// the last-used method promoted to lead (the web's #1112 rule, mirrored
// simply). The email door is a card step of its own, the web's screen-swap
// pattern: address → code → session, serial, with a back affordance.
struct SignInFirstRun: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    // 🤖 Signed out, the add-from-a-link field folds behind "Have an invite
    // link?" (signing in leads); signed in with nothing here it's the main act.
    @State private var linkFieldOpen = false

    /// 🤖 Signed in on this device with no spaces on it — after a sign-in
    /// whose account held none, or on any relaunch since. Without this the
    /// screen fell back to the sign-in doors and the member looked signed
    /// out (the join-loss report).
    private var signedInEmpty: Bool { model.sessionExists && !model.phase.busy }

    var body: some View {
        // At the largest text sizes (or with the keyboard up for the link
        // field) the screen outgrows the display — so it scrolls, while the
        // min height keeps the usual centred layout whenever it fits. One
        // view tree either way: swapping trees would drop the field's focus.
        GeometryReader { geo in
            ScrollView {
                content.frame(minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 16) {
                Image("ElevenMark") // the real Eleven brand mark (purple "11" tile)
                    .resizable()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityHidden(true)
                Text("Welcome to Eleven")
                    .font(.title2.weight(.semibold))
                // The tagline is the welcome pitch — the sealed landing is an
                // unlock moment, not a welcome, and earns no marketing words
                // (Paul, 2026-07-19: the button says everything this state
                // needs).
                if !model.sessionSealed {
                    Text("Secure group chat")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
            }

            // Status / result folds in under the pitch, occupying layout space
            // (no floating toast — the project's inline-feedback rule).
            statusLine
                .frame(minHeight: 22)
                .padding(.top, 14)

            Spacer()

            if model.phase == .syncing {
                // Authenticated; the backup is restoring. RootView carries the
                // user into their first space the moment instances land, so
                // this shows only for the fetch's beat.
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Syncing your spaces…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 48)
            } else {
                SignInDoors(model: model)
                addFromLink
            }
        }
        .padding()
    }

    // ---- 🤖 add from a link -------------------------------------------------

    @ViewBuilder private var addFromLink: some View {
        if signedInEmpty || linkFieldOpen {
            AddFromLinkField(onLink: { app.offerInvite($0) })
                .padding(.horizontal, 32)
                .padding(.top, 12)
                .padding(.bottom, 8)
        } else {
            Button(AddFromLinkCopy.haveALink) { linkFieldOpen = true }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .padding(.bottom, 8)
        }
    }

    // ---- status -------------------------------------------------------------

    @ViewBuilder private var statusLine: some View {
        switch model.phase {
        case .restored(let n):
            Label("\(n) space\(n == 1 ? "" : "s") restored.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .emptyBackup:
            signedInEmptyLine
        case .backedUp(let n):
            Label("Saved \(n) space\(n == 1 ? "" : "s") to Eleven.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .working:
            Text("Confirming it’s you…")
                .font(.callout).foregroundStyle(.secondary)
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .idle, .sealed:
            // 🤖 Signed in with nothing on this device (a relaunch after an
            // empty sign-in, or a locked account): say so, so the screen
            // doesn't read as signed out. This reverses the earlier "sealed
            // says nothing" call — with no spaces AND no word, members took
            // the sealed landing for a sign-out (the join-loss report).
            if model.sessionExists { signedInEmptyLine } else { EmptyView() }
        case .syncing:
            EmptyView()
        }
    }

    private var signedInEmptyLine: some View {
        Text(model.sessionSealed ? AddFromLinkCopy.signedInLocked : AddFromLinkCopy.signedInEmpty)
            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// 🤖 The door stack itself — one door at a time (last-used, else Apple), the
// rest behind "Other ways to sign in", the email door's serial steps, and the
// landed/sealed fold. Split out of SignInFirstRun so every surface that asks
// for a sign-in (the first-run screen, the add-from-link sheet's sign-in-first
// step) runs the SAME doors through the SAME model — never a second copy of
// the ceremonies. The host owns the pitch and status around it.
struct SignInDoors: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    /// Side inset for the stack — the first-run screen's generous 32; a
    /// sheet that already pads its card passes less.
    var inset: CGFloat = 32
    /// The sealed landing's "Sign in a different way" escape — off where
    /// dropping the session would strand what's on screen (the spaces
    /// home's "Unlock your spaces" sheet).
    var offersSwitchAccount = true
    @Environment(\.colorScheme) private var scheme

    private enum EmailStep { case address, code }
    @State private var emailStep: EmailStep?
    @State private var email = ""
    @State private var code = ""
    // Which door the last tap opened — only so the promoted passkey button
    // doesn't spin for an Apple verify that happens to share phase == .working.
    @State private var tapped: HomeSignInModel.SignInMethod?
    // One door at a time: the demoted doors unfold behind this.
    @State private var showAllDoors = false
    @FocusState private var focus: EmailStep?
    // 🤖 The phrase door's sheet (A/D), and the sealed landing's phrase field
    // unfolded in place (F).
    @State private var phraseSheet = false
    @State private var sealedPhraseOpen = false

    var body: some View {
        Group {
            if let step = emailStep {
                emailDoor(step)
            } else if model.phase.signedIn || model.sessionExists {
                // 🤖 A stored session is a landed sign-in even when this
                // launch hasn't run a ceremony (phase .idle after a relaunch)
                // — never the doors again, which read as signed out.
                landed
            } else {
                doors
            }
        }
        // A landed sign-in (any door) folds the email door away; the doors
        // return beneath the status — sealed promotes the passkey to unlock.
        .onChange(of: model.phase) { _, p in
            if p.signedIn {
                emailStep = nil
                email = ""
                code = ""
            }
        }
        // Which web-flow doors this home server has lit (and GitHub's
        // client id) — fetched once per screen; until it lands the three
        // fixed doors stand alone, same as an older server.
        .task { await model.refreshDoors() }
        .onChange(of: model.sessionSealed) { _, sealed in if !sealed { sealedPhraseOpen = false } }
        // 🤖 "Use a secure phrase" (A/D): the field as a sheet, a SecureField
        // with the .password content type so AutoFill offers the saved phrase.
        .sheet(isPresented: $phraseSheet) {
            PhraseSignInSheet { canonical in
                try await model.signInWithPhrase(canonical, into: app)
            }
        }
    }

    // ---- the doors ----------------------------------------------------------

    /// Apple, email, passkey — plus whichever web-flow doors the home server
    /// has lit (Google/Microsoft/GitHub, in the web's fixed brand order) —
    /// with the last-used method promoted to lead. After a sealed anchor
    /// sign-in the passkey leads regardless: it is the one door that
    /// actually opens the backup.
    private var doorOrder: [HomeSignInModel.SignInMethod] {
        // 🤖 The phrase joins the first group, after email — the ways that
        // don't depend on a big platform (mockup A); it leads only as
        // last-used, like every door.
        var order: [HomeSignInModel.SignInMethod] = [.apple, .email, .phrase, .passkey]
        if model.oidcDoors?.githubClientID?.isEmpty == false { order.append(.github) }
        if model.oidcDoors?.microsoft == true { order.append(.microsoft) }
        if model.oidcDoors?.google == true { order.append(.google) }
        let lead: HomeSignInModel.SignInMethod? =
            model.phase == .sealed ? .passkey : HomeSignInModel.lastSignIn
        if let lead, let i = order.firstIndex(of: lead) {
            order.remove(at: i)
            order.insert(lead, at: 0)
        }
        return order
    }

    // A landed sign-in folds the doors away entirely — signed in means no
    // sign-in options. Sealed keeps exactly one control, the passkey,
    // because it is the unlock rather than an alternative; the quiet escape
    // below it covers the wrong-account landing either way.
    // 🤖 Sealed leads with approve-from-a-device (the device-held key: a
    // device you already use holds the key); the passkey stays as the
    // optional extra way in, demoted beneath it and hidden while a request
    // is open.
    private var landed: some View {
        VStack(spacing: 12) {
            if model.sessionSealed && sealedPhraseOpen {
                // 🤖 F: the phrase field has the card to itself; Cancel folds it.
                PhraseEntryView(showsHeading: false) { canonical in
                    try await model.unlockWithPhrase(canonical, into: app)
                }
                Button(PhraseCopy.t("sealed.cancel")) { sealedPhraseOpen = false }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            } else if model.sessionSealed {
                ApproveFromDeviceDoor(model: model, requester: model.approval) {
                    // 🤖 "Use a secure phrase" is the second door — only when
                    // the account has one (decision 4).
                    if model.sealedPhrase {
                        Button {
                            sealedPhraseOpen = true
                        } label: {
                            Label(PhraseCopy.t("sealed.phrase"), systemImage: "character.textbox")
                        }
                        .buttonStyle(DoorButtonStyle(prominent: false))
                        .disabled(model.phase.busy)
                    }
                    door(.passkey, leading: false)
                }
            }
            if offersSwitchAccount {
                Button("Sign in a different way") { model.switchAccount() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .disabled(model.phase.busy) // never mid-ceremony
            }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, 8)
    }

    private var doors: some View {
        // Exactly ONE door at a time — last-used when known, else the
        // platform default — with the rest behind "Other ways to sign in"
        // (Paul 2026-07-19, the web card's rule, mirrored).
        VStack(spacing: 12) {
            ForEach(showAllDoors ? doorOrder : Array(doorOrder.prefix(1)), id: \.self) { method in
                door(method, leading: method == doorOrder.first)
            }
            if !showAllDoors {
                Button("Other ways to sign in") { showAllDoors = true }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, 8)
    }

    @ViewBuilder private func door(_ method: HomeSignInModel.SignInMethod, leading: Bool) -> some View {
        switch method {
        case .apple:
            // Apple's own button (HIG); the model owns the nonce + verify so
            // the session-adoption seam is shared with every other door.
            // While its trip is in flight Apple's control can't host a
            // spinner (the web's pressed door spins — home.js's .loading),
            // so a same-geometry stand-in covers it; the real button stays
            // in the hierarchy, hidden, or the in-flight authorization
            // would be torn down with the view.
            let appleBusy = model.phase.busy && tapped == .apple
            SignInWithAppleButton(.continue) { request in
                tapped = .apple
                model.prepareApple(request)
            } onCompletion: { result in
                Task { await model.handleApple(result, into: app) }
            }
            .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
            .frame(height: DoorButtonStyle.height)
            .disabled(model.phase.busy)
            .opacity(appleBusy ? 0 : 1)
            .overlay {
                if appleBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                            .tint(scheme == .dark ? .black : .white)
                        Text("Signing in…").fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity, minHeight: DoorButtonStyle.height)
                    .foregroundStyle(scheme == .dark ? Color.black : .white)
                    .background(scheme == .dark ? Color.white : .black,
                                in: RoundedRectangle(cornerRadius: DoorButtonStyle.radius,
                                                     style: .continuous))
                }
            }
        case .email:
            Button {
                tapped = .email
                emailStep = .address
                focus = .address
            } label: {
                Text("Continue with email")
            }
            .buttonStyle(DoorButtonStyle(prominent: leading))
            .disabled(model.phase.busy)
        case .passkey:
            // Promoted or listed, the passkey door is the same row shape —
            // only the fill marks the lead (no mixed button types in the
            // list; the Apple control fixes the geometry).
            Button {
                tapped = .passkey
                Task { await model.signIn(into: app) }
            } label: {
                HStack(spacing: 8) {
                    if model.phase == .working && tapped == .passkey {
                        ProgressView()
                            .controlSize(.small)
                            .tint(leading ? .white : nil)
                    } else if leading && model.sessionSealed {
                        // The unlock moment gets the passkey glyph — the icon
                        // carries what the trimmed copy no longer spells out.
                        Image(systemName: "person.badge.key.fill")
                    }
                    Text(leading || model.sessionSealed ? passkeyLeadLabel : "Sign in with a passkey")
                }
            }
            .buttonStyle(DoorButtonStyle(prominent: leading))
            .disabled(model.phase.busy)
        case .phrase:
            Button {
                tapped = .phrase
                phraseSheet = true
            } label: {
                Label(PhraseCopy.t("door.phrase"), systemImage: "character.textbox")
            }
            .buttonStyle(DoorButtonStyle(prominent: leading))
            .disabled(model.phase.busy)
        case .google, .microsoft, .github:
            // The web-flow doors: a browser sheet, not a native one — same
            // row geometry, the provider's mark carrying the brand.
            let door = OIDCDoor(rawValue: method.rawValue) ?? .google
            Button {
                tapped = method
                Task { await model.signInWithOidc(door, into: app) }
            } label: {
                HStack(spacing: 8) {
                    if model.phase == .working && tapped == method {
                        ProgressView()
                            .controlSize(.small)
                            .tint(leading ? .white : nil)
                    } else {
                        Image("Door\(door.display)")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    }
                    Text("Continue with \(door.display)")
                }
            }
            .buttonStyle(DoorButtonStyle(prominent: leading))
            .disabled(model.phase.busy)
        }
    }

    private var passkeyLeadLabel: String {
        if model.phase == .working && tapped == .passkey { return "Signing in…" }
        if model.sessionSealed { return "Unlock with your passkey" }
        return "Sign in with a passkey"
    }

    // ---- the email door -----------------------------------------------------

    @ViewBuilder private func emailDoor(_ step: EmailStep) -> some View {
        VStack(spacing: 12) {
            HStack {
                // Serial steps: code backs to the address, address backs to
                // the doors — a typo'd address is one tap away either way.
                Button {
                    if step == .code {
                        emailStep = .address
                        code = ""
                        focus = .address
                    } else {
                        emailStep = nil
                    }
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                        .font(.subheadline)
                }
                .accessibilityLabel(step == .code ? "Back to your email address" : "Back to sign-in")
                Spacer()
            }
            Text("Sign in with email")
                .font(.headline)

            if step == .address {
                TextField("you@example.com", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .focused($focus, equals: .address)
                    .onSubmit { if emailValid { sendCode() } }
                    .accessibilityLabel("Your email address")
                Button(action: sendCode) {
                    HStack(spacing: 8) {
                        if model.phase == .working { ProgressView().controlSize(.small).tint(.white) }
                        Text("Send code")
                    }
                }
                .buttonStyle(DoorButtonStyle(prominent: true))
                .disabled(model.phase.busy || !emailValid)
                // The web's note, word for word — under the address field.
                Text("We never keep your email address. No spam, ever.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            } else {
                Text("Check your email for a 6-digit code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                TextField("6-digit code", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .font(.title3.monospacedDigit())
                    .focused($focus, equals: .code)
                    .onChange(of: code) { _, v in
                        // Digits only, six of them — mirrors the web's input.
                        let digits = String(v.filter(\.isNumber).prefix(6))
                        if digits != v { code = digits }
                    }
                    .accessibilityLabel("The 6-digit code from your email")
                Button(action: verifyCode) {
                    HStack(spacing: 8) {
                        if model.phase == .working { ProgressView().controlSize(.small).tint(.white) }
                        Text("Sign in")
                    }
                }
                .buttonStyle(DoorButtonStyle(prominent: true))
                .disabled(model.phase.busy || code.count != 6)
            }
        }
        .padding(.horizontal, inset)
        .padding(.bottom, 8)
        .onAppear { focus = step }
    }

    // The server's own bar (email.go): non-empty, has an @, fits an address.
    private var emailValid: Bool {
        let addr = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return !addr.isEmpty && addr.contains("@") && addr.count <= 254
    }

    private func sendCode() {
        let addr = email.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if await model.requestEmailCode(email: addr) {
                emailStep = .code
                focus = .code
            }
        }
    }

    private func verifyCode() {
        let addr = email.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await model.verifyEmailCode(email: addr, code: code, into: app) }
    }
}

// 🤖 The sealed landing's lead door — "Approve from a device you already
// use" — in the door geometry, with the live exchange (code, "The codes
// match", Cancel — the shared LChatCore panel) folding in beneath it. The
// demoted extra way in (the passkey door) rides along via `alternative` and
// hides while a request is open, like the web's sealed card.
struct ApproveFromDeviceDoor<Alternative: View>: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    @ObservedObject var requester: ApprovalRequester
    @ViewBuilder var alternative: () -> Alternative

    var body: some View {
        VStack(spacing: 12) {
            let live = requester.state.isLive
            if !live {
                Button {
                    model.askForApproval(into: app)
                } label: {
                    HStack(spacing: 8) {
                        if requester.starting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "iphone.and.arrow.forward")
                                .accessibilityHidden(true)
                        }
                        Text(requester.hasAttempted ? HomeApprovalCopy.askAgain : HomeApprovalCopy.startButton)
                    }
                }
                .buttonStyle(DoorButtonStyle(prominent: true))
                .disabled(requester.starting || model.phase.busy)
            }
            ApprovalRequestPanel(model: requester, deviceNoun: DeviceName.current,
                                 primaryStyle: DoorButtonStyle(prominent: true))
            if !live {
                alternative()
            }
        }
    }
}

// 🤖 The spaces home's "Unlock your spaces" (account menu, sealed session):
// the same sealed landing as first run, in a sheet — approve from a device
// you already use, or the passkey — that closes itself once unlocked.
struct UnlockSpacesSheet: View {
    @ObservedObject var model: HomeSignInModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Text("Your spaces are saved in your Eleven account. Open them here from a device where they already open.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                    if case .failed(let msg) = model.phase {
                        Label(msg, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    SignInDoors(model: model, offersSwitchAccount: false)
                }
            }
            .navigationTitle("Unlock your spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        model.approval.cancel()
                        dismiss()
                    }
                }
            }
        }
        .onChange(of: model.sessionSealed) { _, sealed in
            if !sealed { dismiss() }
        }
    }
}

// 🤖 Approve a new device — the account menu's way to the approver card (the
// spaces home also shows it inline while a request is open).
struct ApproveDeviceSheet: View {
    @ObservedObject var inbox: ApprovalInbox
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if inbox.hasRequest {
                        ApprovalInboxCard(inbox: inbox, primaryStyle: DoorButtonStyle(prominent: true))
                    } else {
                        Text("No device is asking to open your spaces right now.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
            .navigationTitle("Approve a new device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await inbox.checkInbox() }
    }
}

// 🤖 Ways to unlock (was "Your devices") — the account menu's inset grouped
// list of everything that opens the saved spaces: devices, keys in a
// password manager, the phrase (LChatCore WaysToUnlockView, which also runs
// Add / Replace / Remove a phrase). Removing THIS iPhone is signing out,
// which RootView owns (with its only-way-in confirmation).
struct WaysToUnlockSheet: View {
    var doors: PhraseConfirmDoors
    var onSignOutHere: () -> Void
    @StateObject private var model = HomeDevicesModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WaysToUnlockView(model: model, doors: doors, onSignOutHere: onSignOutHere)
                .refreshable { await model.load() }
                .navigationTitle(PhraseCopy.t("manage.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

// 🤖 "Use a secure phrase" (A/D) — the one masked field in a sheet titled
// "Your phrase". A landed sign-in closes it; the first-run screen behind
// carries on exactly as for every other door.
struct PhraseSignInSheet: View {
    var signIn: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                PhraseEntryView { canonical in
                    try await signIn(canonical)
                    dismiss()
                }
                .padding(20)
            }
            .navigationTitle(PhraseCopy.t("signin.label"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(PhraseCopy.t("card.cancel")) { dismiss() }
                }
            }
        }
    }
}

// 🤖 One geometry for every door (Paul, 2026-07-19): the Apple control fixes
// the shape — full-width, 50pt, low-radius continuous corners — and no other
// button type may sit beside it in the list. Prominent = the promoted door
// (or a step's main action); plain = a demoted row. The pressed door hosts
// its own spinner (the web's .loading rule), so busy state lives in the
// button, not beside it.
private struct DoorButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled

    static let radius: CGFloat = 12
    static let height: CGFloat = 50

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, minHeight: Self.height)
            .foregroundStyle(prominent ? Color.white : Color.accentColor)
            .background(prominent ? Color.accentColor : Color(.secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
            .opacity((configuration.isPressed ? 0.75 : 1) * (enabled ? 1 : 0.55))
    }
}
