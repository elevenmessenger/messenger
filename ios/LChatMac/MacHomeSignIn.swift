import AppKit
import AuthenticationServices
import CryptoKit
import LChatCore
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
        case syncing           // authenticated; fetching + restoring the backup
        case restored(Int)     // servers added to this Mac
        case emptyBackup       // signed in; account holds no servers yet
        case failed(String)

        var busy: Bool { self == .working || self == .syncing }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var sessionExists = HomeSessionStore.load() != nil

    func signIn(into app: MacAppState) async {
        guard #available(macOS 15.0, *) else {
            phase = .failed("Sign in with Eleven needs macOS 15.")
            return
        }
        guard let anchor = NSApp.keyWindow ?? NSApp.windows.first else {
            phase = .failed("Couldn't find a window to present the passkey sheet.")
            return
        }
        phase = .working
        do {
            let result = try await HomeAuth(anchor: anchor).signIn()
            phase = .syncing // the sheet is down; the blob fetch + restore runs
            phase = try await restore(result, into: app)
            sessionExists = HomeSessionStore.load() != nil
        } catch let e as ASAuthorizationError {
            phase = e.code == .canceled ? .idle
                : .failed("\(e.localizedDescription) (AS \(e.code.rawValue))")
        } catch is CryptoKitError {
            // The ceremony ran but the PRF-derived key didn't open the vault —
            // in practice a third-party provider (1Password) answered with a
            // different passkey, or returned a PRF the DEK wasn't wrapped for.
            phase = .failed("That passkey couldn't unlock your backup. If you have more than one Eleven passkey, choose the one in Apple Passwords (Touch ID) from the sheet's options.")
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func signOut() {
        HomeSessionStore.clear()
        sessionExists = false
        phase = .idle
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
                    credentials: .init(token: inst.deviceToken, userPub: inst.userPub,
                                       userPriv: inst.userPriv, name: inst.screenName))
            }
            let sealed = try HomeVault.sealFresh(HomeVault.Contents(v: 1, servers: servers),
                                                 credentialID: result.credentialID,
                                                 prf: result.prf)
            guard try await HomeClient().putBlob(token: result.token, bytes: sealed.bytes,
                                                 ifMatch: "0") != nil else {
                return .failed("Couldn't store a backup — try again.")
            }
            HomeSessionStore.save(HomeSession(token: result.token,
                                              credentialID: result.credentialID,
                                              dek: sealed.dek))
            return servers.isEmpty ? .emptyBackup : .restored(0)
        }
        guard let opened = try HomeVault.open(fetch.bytes,
                                              credentialID: result.credentialID,
                                              prf: result.prf) else {
            return .failed("This passkey isn't part of your Eleven backup.")
        }
        HomeSessionStore.save(HomeSession(token: result.token,
                                          credentialID: result.credentialID,
                                          dek: opened.dek))
        let added = app.applyVault(opened.contents.servers)
        app.syncHome()
        return added > 0 ? .restored(added) : .emptyBackup
    }
}

// The Settings section (MacSettingsView mounts it above Theme): one line of
// state and one action, matching the pane's quiet register.
struct HomeSignInSection: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject var model: MacHomeSignIn

    var body: some View {
        Section("Eleven") {
            if model.sessionExists {
                LabeledContent("Signed in") {
                    Button("Sign Out") { model.signOut() }
                }
                if case .restored(let n) = model.phase, n > 0 {
                    Text("\(n) space\(n == 1 ? "" : "s") restored.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("Your server list syncs with Eleven — stars and order follow you between devices.")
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
                if model.phase == .syncing {
                    Text("Syncing your spaces…").font(.footnote).foregroundStyle(.secondary)
                }
                if case .failed(let msg) = model.phase {
                    Text(msg).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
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
                    if #available(macOS 15.0, *) {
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

                        // The home page's privacy pitch, word for word.
                        Text("No signup required. We don't store any personal details. We can't spam what we don't have.")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                    }
                    Button("Add with an invite link") { app.showAdd = true }
                        .buttonStyle(.link)
                        .padding(.top, 2)
                        .disabled(model.phase.busy)
                }
                .padding(.bottom, 48)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var statusLine: some View {
        switch model.phase {
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.secondary)
        case .emptyBackup:
            Text("Signed in — no spaces backed up yet. Add one with an invite link.")
                .font(.callout).foregroundStyle(.secondary)
        case .restored(let n):
            // Visible only in the beat before the rail fills and RootView
            // swaps this screen out.
            Label("\(n) space\(n == 1 ? "" : "s") restored.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .idle, .working, .syncing:
            EmptyView()
        }
    }
}
