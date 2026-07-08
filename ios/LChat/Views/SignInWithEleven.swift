import AuthenticationServices
import CryptoKit
import LChatCore
import SwiftUI
import UIKit

// 🤖 "Sign in with Eleven" — the first-run hero path. A passkey to
// home.elevenmessenger.com restores your saved server list onto this device
// (the web's backup store, now reachable natively). The ceremony + crypto live
// in LChatCore (HomeAuth / HomeVault / HomeCrypto); this file is the iOS
// presentation plus the orchestration that turns a restored vault into
// SavedInstances. The app still targets iOS 17 — the PRF ceremony (iOS 18) is
// runtime-gated, so iOS 17 members keep the app and simply don't get this
// feature (the affordances hide below 18).
//
// The PRF output never leaves the device: HomeAuth returns it, HomeVault derives
// the unwrap key from it in memory, and it's dropped when this model deallocates.

@MainActor
final class HomeSignInModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working           // the passkey sheet is up
        case syncing           // authenticated; fetching + restoring the backup
        case restored(Int)     // servers added to this device
        case emptyBackup       // signed in; the account holds no servers yet
        case backedUp(Int)     // N servers sealed into a (new or empty) backup
        case failed(String)
        // No "noPasskey" case: the API can't distinguish "no passkey existed"
        // from a cancelled sheet (both surface as .canceled), so the guidance
        // lives as static idle copy on the first-run screen instead.

        var busy: Bool { self == .working || self == .syncing }
    }
    @Published private(set) var phase: Phase = .idle
    /// Whether a home session exists on this device — @Published so EVERY
    /// surface (first-run, drawer) reacts to a sign-in made on any of them.
    /// A stale one-shot copy here once left "Back up this device" visible
    /// after sign-in, a path to accidentally minting a second account.
    @Published private(set) var sessionExists = HomeSessionStore.load() != nil

    init() {}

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
            phase = .syncing // the sheet is down; the blob fetch + restore runs
            phase = try await restore(result, into: app)
            sessionExists = HomeSessionStore.load() != nil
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
        sessionExists = HomeSessionStore.load() != nil
        phase = .idle
    }

    /// Forget the home session — the device keeps its servers, it just stops
    /// syncing them until the next sign-in. (The passkey itself is untouched.)
    func signOut() {
        HomeSessionStore.clear()
        sessionExists = false
        phase = .idle
    }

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
            let contents = HomeVault.Contents(v: 1, servers: Self.vaultServers(from: app.instances))
            let sealed = try HomeVault.sealFresh(contents, credentialID: result.credentialID,
                                                 prf: result.prf)
            // If-Match "0" claims "no blob yet" — a fresh account always has none.
            guard try await HomeClient().putBlob(token: result.token, bytes: sealed.bytes,
                                                 ifMatch: "0") != nil else {
                phase = .failed("Couldn't save your spaces — try again.")
                return
            }
            HomeSessionStore.save(HomeSession(token: result.token,
                                              credentialID: result.credentialID,
                                              dek: sealed.dek))
            sessionExists = true
            phase = .backedUp(app.instances.count)
        } catch let e as ASAuthorizationError {
            phase = e.code == .canceled ? .idle
                : .failed("\(e.localizedDescription) (AS \(e.code.rawValue))")
        } catch {
            phase = .failed((error as? HomeClientError).map(Self.message) ?? error.localizedDescription)
        }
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
            HomeSessionStore.save(HomeSession(token: result.token,
                                              credentialID: result.credentialID,
                                              dek: sealed.dek))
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
        HomeSessionStore.save(HomeSession(token: result.token,
                                          credentialID: result.credentialID,
                                          dek: opened.dek))
        var added = 0
        for server in opened.contents.servers {   // array order is the master order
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
                archived: server.isArchived ? true : nil
            ))
            added += 1
        }
        // Vault wins for servers on BOTH sides: its stars/names/order apply to
        // the device before anything flows back.
        app.applyVault(opened.contents.servers.map {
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
                                   userPriv: inst.userPriv, name: inst.screenName))
        }
    }

    private static func message(_ e: HomeClientError) -> String {
        switch e {
        case .network: return "Couldn't reach Eleven. Check your connection and try again."
        case .http(let code, _): return "Eleven turned that down (\(code)). Try again in a moment."
        }
    }

    // The key window backs the ASAuthorizationController's presentation anchor.
    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
    }
}

// The first-run screen: "Sign in with Eleven" is the hero; joining a specific
// chat by invite link (paste / QR) is demoted to a quiet secondary action.
struct SignInFirstRun: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var model: HomeSignInModel
    /// Opens the existing invite-link / QR add sheet.
    var onAddLink: () -> Void

    var body: some View {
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
                Text("The group chat of dreams")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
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
                VStack(spacing: 12) {
                    Button(action: { Task { await model.signIn(into: app) } }) {
                        HStack(spacing: 8) {
                            if model.phase == .working { ProgressView().controlSize(.small) }
                            Text(model.phase == .working ? "Signing in…" : "Sign in")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.phase.busy)

                    // The home page's privacy pitch, word for word.
                    Text("No signup required. We don't store any personal details. We can't spam what we don't have.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)

                    Button("Add with an invite link", action: onAddLink)
                        .font(.callout)
                        .padding(.top, 2)
                        .disabled(model.phase.busy)
                }
                .padding(.horizontal, 32)
                .padding(.bottom, 8)
            }
        }
        .padding()
    }

    @ViewBuilder private var statusLine: some View {
        switch model.phase {
        case .restored(let n):
            Label("\(n) space\(n == 1 ? "" : "s") restored.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .emptyBackup:
            Text("Signed in — no spaces saved yet. Add one with an invite link.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .backedUp(let n):
            Label("Saved \(n) space\(n == 1 ? "" : "s") to Eleven.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .idle, .working, .syncing:
            EmptyView()
        }
    }
}
