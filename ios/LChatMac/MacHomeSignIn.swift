import AppKit
import AuthenticationServices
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
        case idle, working
        case restored(Int)     // servers added to this Mac
        case emptyBackup       // signed in; account holds no servers yet
        case failed(String)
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
            phase = try await restore(result, into: app)
            sessionExists = HomeSessionStore.load() != nil
        } catch let e as ASAuthorizationError {
            phase = e.code == .canceled ? .idle
                : .failed("\(e.localizedDescription) (AS \(e.code.rawValue))")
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
                    if model.phase == .working {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Sign In with Eleven…") {
                            Task { await model.signIn(into: app) }
                        }
                    }
                }
                if case .failed(let msg) = model.phase {
                    Text(msg).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }
}
