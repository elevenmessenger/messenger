import AppKit
import AuthenticationServices
import CryptoKit
import LChatCore
import Security
import SwiftUI

// 🤖 "Sign in with Eleven" on the Mac — the Settings-pane counterpart of the
// iOS drawer flow (HomeSignInModel): a passkey to home.elevenmessenger.com
// restores the saved server list onto this Mac and starts the star/order sync
// (MacAppState.syncHome, dormant until a session exists).
//
// ACTIVATION: the ceremony needs (1) macOS 15 (PRF — runtime-gated below, the
// target stays 14) and (2) the webcredentials associated domain, which needs a
// real Development profile — flip CODE_SIGN_ENTITLEMENTS to
// LChatMac-Dev.entitlements in project.yml once this Mac is registered in the
// team. Until then the ceremony fails with "not associated with domain".
//
// The PRF output never leaves this process; only the link token + blob DEK
// persist (Keychain, HomeSessionStore) — same posture as iOS.
@MainActor
final class MacHomeSignIn: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working           // the passkey sheet is up
        case browser           // handed to the default browser; awaiting the callback
        case syncing           // authenticated; fetching + restoring the backup
        case restored(Int)     // servers added to this Mac
        case emptyBackup       // signed in; account holds no servers yet
        case failed(String)

        var busy: Bool { self == .working || self == .syncing }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var sessionExists = HomeSessionStore.load() != nil

    func signIn(into app: MacAppState) async {
        // The pre-macOS-15 path can't run the native ceremony at all — the
        // browser can (its own WebAuthn), so go straight there.
        guard #available(macOS 15.0, *) else {
            signInViaBrowser()
            return
        }
        guard let anchor = NSApp.keyWindow ?? NSApp.windows.first else {
            phase = .failed("Couldn't find a window to sign in from.")
            return
        }
        phase = .working
        do {
            let result: HomeAuth.Result
            do {
                result = try await HomeAuth(anchor: anchor).signIn()
            } catch let e as ASAuthorizationError where e.code == .canceled {
                phase = .idle // the member closed the sheet — never bounce them
                return
            } catch {
                // The native ceremony itself failed — no associated-domain
                // entitlement (every Developer ID build today: AS 1004), no
                // provider, whatever. The browser ceremony is the route that
                // works, so take it instead of explaining a fallback link
                // nobody clicks.
                signInViaBrowser()
                return
            }
            phase = .syncing // the sheet is down; the blob fetch + restore runs
            phase = try await restore(result, into: app)
            sessionExists = HomeSessionStore.load() != nil
        } catch is CryptoKitError {
            // The ceremony RAN but the PRF-derived key didn't open the vault —
            // in practice 1Password's native provider, whose PRF doesn't match
            // its own browser extension's (what the backup is wrapped in). The
            // browser ceremony is exactly the one that works: failover.
            signInViaBrowser()
        } catch {
            // Post-ceremony failures that aren't a key mismatch (the blob
            // fetch died, etc.) — the browser wouldn't fare better; say so.
            phase = .failed(error.localizedDescription)
        }
    }

    /// Sign out = clear this Mac: there's no half-signed-out state with a
    /// passkey — the spaces live in the member's Eleven account and the next
    /// sign-in restores them. A last sync push first (so seconds-old changes
    /// reach the account), then the full local wipe, then a fresh relaunch
    /// (the running UI is saturated with the wiped state).
    func signOut(from app: MacAppState) async {
        if let session = HomeSessionStore.load() {
            _ = await HomeSync.push(instances: app.instancesInRailOrder(), session: session)
        }
        AppReset.wipeAll()
        sessionExists = false
        phase = .idle
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// Re-read the Keychain session: another surface's model (the first-run
    /// hero, the browser handoff) may have signed in or out since this one was
    /// created — Settings' copy went stale and hid its Sign Out button.
    func refreshSession() {
        sessionExists = HomeSessionStore.load() != nil
    }

    // ---- browser-assisted sign-in ------------------------------------------
    // 1Password's native macOS provider returns a PRF that doesn't match its
    // own browser extension's (the context backups are wrapped in), so the
    // ceremony that WORKS runs in the browser: we generate an ephemeral
    // keypair + nonce, open /restore with {app:1, nonce, ephPub}, and the page
    // sends the session back over elevenmessenger://home-session, ECIES-wrapped
    // to the ephemeral key — which never leaves this process.

    private static var pendingHandoff:
        (model: MacHomeSignIn, priv: P256.KeyAgreement.PrivateKey, nonce: String)?

    func signInViaBrowser() {
        let priv = P256.KeyAgreement.PrivateKey()
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)
        let nonce = Data(nonceBytes).base64urlEncodedString()
        Self.pendingHandoff = (self, priv, nonce)
        let payload: [String: Any] = [
            "app": 1, "nonce": nonce,
            "ephPub": Data(priv.publicKey.x963Representation).base64urlEncodedString(),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://home.elevenmessenger.com/restore#"
                            + json.base64urlEncodedString()) else { return }
        phase = .browser
        NSWorkspace.shared.open(url)
    }

    /// The always-alive model (RootView's) that receives sign-in links opened
    /// via the custom scheme — there's no pending request to route those by.
    /// A link that arrives before RootView registers (a cold launch straight
    /// from the /link page) parks here and is consumed at registration.
    static weak var linkReceiver: MacHomeSignIn? {
        didSet {
            guard let model = linkReceiver, let (raw, app) = pendingLink else { return }
            pendingLink = nil
            Task { await model.consumeSignInLink(raw, into: app) }
        }
    }
    private static var pendingLink: (raw: String, app: MacAppState)?

    /// Routes the custom-scheme callbacks (LChatMacApp.onOpenURL). Returns
    /// whether the URL was ours (claimed even when nothing is pending, so it
    /// never falls through to another parser).
    static func handleCallback(_ url: URL, into app: MacAppState) -> Bool {
        if url.host == "home-link" {
            // The /link page's "Open in Eleven": same consume as a paste.
            let raw = url.absoluteString
            guard let model = linkReceiver else {
                pendingLink = (raw, app)
                return true
            }
            Task { await model.consumeSignInLink(raw, into: app) }
            return true
        }
        guard url.host == "home-session" else { return false }
        guard let (model, priv, nonce) = pendingHandoff else { return true }
        pendingHandoff = nil
        Task { await model.completeBrowserSignIn(url, priv: priv, nonce: nonce, into: app) }
        return true
    }

    // ---- sign in from another device (HomeLink; home/devicelink.go) ---------
    // The rung for the member whose passkey no provider on this Mac can reach:
    // a device that IS signed in mints a one-time link, this Mac consumes it,
    // and every saved space restores at once.

    func consumeSignInLink(_ raw: String, into app: MacAppState) async {
        phase = .syncing
        do {
            let session = try await HomeLink.consume(raw)
            phase = await adopt(session, into: app)
        } catch is HomeLink.HomeLinkError {
            phase = .failed("That doesn't look like a sign-in link — copy the whole link and try again.")
        } catch HomeClientError.http(404, _) {
            phase = .failed("That sign-in link has expired or was already used — make a fresh one on your signed-in device.")
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// The shared adoption tail: given a ready session (from the browser
    /// handoff or a sign-in link), fetch the vault, open it, persist the
    /// session, and fill the rail. Save-before-apply, so a crash mid-apply
    /// still leaves the Mac signed in.
    private func adopt(_ session: HomeSession, into app: MacAppState) async -> Phase {
        guard let dek = session.dek else {
            return .failed("That sign-in couldn't unlock your spaces — try again.")
        }
        do {
            guard let fetch = try await HomeClient().fetchBlob(token: session.token) else {
                return .failed("Signed in — nothing saved on this account yet.")
            }
            let contents = try HomeVault.open(fetch.bytes, dek: dek)
            HomeSessionStore.save(session)
            sessionExists = true
            let added = app.applyVault(contents.servers, removed: contents.removed)
            app.syncHome()
            return added > 0 ? .restored(added) : .emptyBackup
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func completeBrowserSignIn(_ url: URL, priv: P256.KeyAgreement.PrivateKey,
                                       nonce: String, into app: MacAppState) async {
        phase = .syncing
        struct Handoff: Decodable {
            let v: Int
            let token: String
            let credId: String
            let dek: String
        }
        do {
            guard let frag = url.fragment?.removingPercentEncoding ?? url.fragment,
                  let backData = Data(base64urlEncoded: frag),
                  let back = try? JSONSerialization.jsonObject(with: backData) as? [String: String],
                  back["nonce"] == nonce, let wrapped = back["wrapped"] else {
                phase = .failed("The browser handoff didn't match this app's request — try again.")
                return
            }
            let session = try ECIES.unwrapBytes(wrappedB64: wrapped, priv: priv)
            let h = try JSONDecoder().decode(Handoff.self, from: session)
            guard let dekRaw = Data(base64urlEncoded: h.dek), dekRaw.count == 32 else {
                phase = .failed("The browser sent an unusable session — try again.")
                return
            }
            phase = await adopt(HomeSession(token: h.token, credentialID: h.credId,
                                            dek: SymmetricKey(data: dekRaw)), into: app)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Vault-wins merge, the Mac shape: upsert SavedInstances (identity + star),
    /// make sure each restored server has a rail entry (SavedChat), and only
    /// then push — so the write-back can't wipe vault state (the iOS lesson).
    @available(macOS 15.0, *)
    private func restore(_ result: HomeAuth.Result, into app: MacAppState) async throws -> Phase {
        guard let fetch = try await HomeClient().fetchBlob(token: result.token) else {
            // Blob-less account: recoverable right now with the PRF in hand
            // (mirrors the iOS path — bailing was a permanent dead-end). Seal
            // the Mac's servers straight into the first envelope — an empty
            // seal + async push raced and misreported the result.
            let servers = app.instancesInRailOrder().map { inst in
                HomeVault.Server(
                    url: inst.origin,
                    name: inst.groupName.isEmpty ? nil : inst.groupName,
                    starred: inst.isStarred ? true : nil,
                    archived: inst.isArchived ? true : nil,
                    credentials: .init(token: inst.deviceToken, userPub: inst.userPub,
                                       userPriv: inst.userPriv, name: inst.screenName))
            }
            let sealed = try HomeVault.sealFresh(HomeVault.Contents(v: 1, servers: servers),
                                                 credentialID: result.credentialID,
                                                 prf: result.prf)
            guard try await HomeClient().putBlob(token: result.token, bytes: sealed.bytes,
                                                 ifMatch: "0") != nil else {
                return .failed("Couldn't save your spaces — try again.")
            }
            HomeSessionStore.save(HomeSession(token: result.token,
                                              credentialID: result.credentialID,
                                              dek: sealed.dek))
            return servers.isEmpty ? .emptyBackup : .restored(0)
        }
        guard let opened = try HomeVault.open(fetch.bytes,
                                              credentialID: result.credentialID,
                                              prf: result.prf) else {
            return .failed("That sign-in doesn't unlock these spaces.")
        }
        HomeSessionStore.save(HomeSession(token: result.token,
                                          credentialID: result.credentialID,
                                          dek: opened.dek))
        let added = app.applyVault(opened.contents.servers, removed: opened.contents.removed)
        app.syncHome()
        return added > 0 ? .restored(added) : .emptyBackup
    }
}

// The sign-in state + Sign Out rows (MacSettingsView mounts them at the
// BOTTOM of the combined Profile section — Paul, 2026-07-15): one line of
// state and one action, matching the pane's quiet register. Rows, not a
// Section — the caller owns the section so identity and account read as one
// piece.
struct HomeSignInSection: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @State private var confirmSignOut = false

    var body: some View {
        Group {
            if model.sessionExists {
                LabeledContent("Signed in") {
                    Button("Sign Out…") { confirmSignOut = true }
                }
                .confirmationDialog(
                    "Sign out? Your spaces, messages and keys are removed from this Mac. Sign back in to get them back.",
                    isPresented: $confirmSignOut, titleVisibility: .visible
                ) {
                    Button("Sign Out & Clear This Mac", role: .destructive) {
                        Task { await model.signOut(from: app) }
                    }
                }
                if case .restored(let n) = model.phase, n > 0 {
                    Text("\(n) space\(n == 1 ? "" : "s") restored.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("Your space list syncs with Eleven — stars and order follow you between devices.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                LabeledContent("Not signed in") {
                    if model.phase.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Sign In with Eleven…") {
                            Task { await model.signIn(into: app) }
                        }
                    }
                }
                Button("Use your browser to sign in") { model.signInViaBrowser() }
                    .buttonStyle(.link)
                    .disabled(model.phase.busy)
                if model.phase == .syncing {
                    Text("Syncing your spaces…").font(.footnote).foregroundStyle(.secondary)
                }
                if model.phase == .browser {
                    Text("Finishing sign-in in your browser…").font(.footnote).foregroundStyle(.secondary)
                }
                if case .failed(let msg) = model.phase {
                    Text(msg).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        // Signing in happens on OTHER surfaces too — re-check whenever the
        // pane shows, so this section never claims "Not signed in" stale.
        .onAppear { model.refreshSession() }
    }
}

// The Mac's first-run hero — iOS's SignInFirstRun in the Mac idiom, shown by
// RootView while the rail is empty. Sign in restores the backup and the rail
// fills in place (applyVault selects the first space); the invite-link path
// opens the same Add sheet as the + button. The ceremony is macOS 15-only
// (PRF), so below that the screen offers just the invite-link path.
struct MacFirstRun: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @State private var showFromDevice = false

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image("ElevenMark")
                .resizable()
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text("Welcome to Eleven")
                .font(.title2.weight(.semibold))
            Text("The group chat of dreams")
                .foregroundStyle(.secondary)

            // Status folds in under the pitch, occupying layout space (the
            // inline-feedback rule — nothing floats).
            statusLine
                .frame(minHeight: 22)
                .padding(.top, 10)

            Spacer()

            if model.phase == .syncing {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Syncing your spaces…").foregroundStyle(.secondary)
                }
                .padding(.bottom, 56)
            } else {
                VStack(spacing: 10) {
                    // One button, always: the model routes it — native ceremony
                    // where it can run, automatic browser failover everywhere
                    // else (no entitlement, 1Password's PRF mismatch, pre-15).
                    // The old "Use your browser" link is gone; nobody clicked it.
                    Button {
                        Task { await model.signIn(into: app) }
                    } label: {
                        Text(model.phase.busy ? "Signing in…" : "Sign in")
                            .fontWeight(.semibold)
                            .frame(width: 200)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.phase.busy)

                    // The no-ceremony rung: a device that's already signed in
                    // mints a link, this Mac pastes it (SignInFromDeviceSheet).
                    Button("Sign in from another device…") { showFromDevice = true }
                        .buttonStyle(.link)
                        .disabled(model.phase.busy)

                    // The home page's privacy pitch, word for word.
                    Text("No signup required. We don't store any personal details. We can't spam what we don't have.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                }
                .padding(.bottom, 48)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showFromDevice) { SignInFromDeviceSheet(model: model) }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.phase {
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary)
        case .emptyBackup:
            Text("Signed in — nothing saved on this account yet. Join a space in your browser first.")
                .font(.callout).foregroundStyle(.secondary)
        case .restored(let n):
            // Visible only in the beat before the rail fills and RootView
            // swaps this screen out.
            Label("\(n) space\(n == 1 ? "" : "s") restored.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .browser:
            Text("Finishing sign-in in your browser…")
                .font(.callout).foregroundStyle(.secondary)
        case .idle, .working, .syncing:
            EmptyView()
        }
    }
}

// 🤖 Paste a sign-in link minted on a signed-in device (HomeLink /
// home/devicelink.go) — the rung for a Mac whose usual sign-in can't run
// (a passkey no provider here can reach): nothing in this flow needs one.
// Every saved space comes over in the one paste.
struct SignInFromDeviceSheet: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in from another device")
                .font(.headline)
            Text("On a device where Eleven works — your iPhone, or home.elevenmessenger.com in any browser — choose “Sign in a new device”, then paste the link it gives you here.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://home.elevenmessenger.com/link#…", text: $link)
                .textFieldStyle(.roundedBorder)
                .disabled(model.phase.busy)
                .onSubmit(go)
            if case .failed(let msg) = model.phase {
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase.busy)
                Spacer()
                Button(action: go) {
                    if model.phase.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Sign In")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.phase.busy)
            }
        }
        .padding(20)
        .frame(width: 460)
        // Success fills the rail behind the sheet — get out of the way.
        .onChange(of: model.phase) { _, p in
            if case .restored = p { dismiss() }
            if p == .emptyBackup { dismiss() }
        }
    }

    private func go() {
        let raw = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        Task { await model.consumeSignInLink(raw, into: app) }
    }
}
