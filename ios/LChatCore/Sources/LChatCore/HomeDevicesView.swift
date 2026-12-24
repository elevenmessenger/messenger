import SwiftUI

// 🤖 "Ways to unlock" (was "Your devices") — the web's account-menu screen
// (home.js § your devices / phrase sign-in G), one model for iOS and the
// Mac; the view is WaysToUnlockView (PhraseFlows.swift). Every device whose
// own wrap can open the saved list, oldest first, this one marked; keys in a
// password manager, each marked by whether it opens the spaces; and the
// phrase. Removing another device makes it stick (HomeSync.removeDevice):
// it's signed out of Eleven and needs approving again; removing THIS one is
// signing out, which the host owns (with its own only-way-in guard).
// Feedback is inline; the only modal is the platform's own are-you-sure.

@MainActor
public final class HomeDevicesModel: ObservableObject {
    @Published public private(set) var rows: [HomeDeviceRemoval.Row] = []
    @Published public private(set) var others = 0
    @Published public private(set) var passwordManager: [HomeSync.PasswordManagerKey] = []
    @Published public private(set) var hasPhrase = false
    @Published public private(set) var phraseAdded: Double = 0
    /// Keys-map entries in the vault — the remove-phrase guard's "something
    /// else can open the spaces" (home.js unlockCount).
    @Published public private(set) var unlockCount = 0
    /// The spaces are open here AND saved — what cutting a new key needs.
    @Published public private(set) var canMakePhrase = false
    @Published public private(set) var loading = false
    @Published public private(set) var busyID: String?
    /// 🤖 Said under the saved keys: "Fix this" worked.
    @Published public private(set) var keyStatus: String?
    /// The inline result line, and whether it's an error.
    @Published public private(set) var status: String?
    @Published public private(set) var statusIsError = false

    public init() {}

    public func load() async {
        loading = true
        defer { loading = false }
        do {
            let w = try await HomeSync.unlockWays()
            rows = w.rows
            others = w.others
            passwordManager = w.passwordManager
            hasPhrase = w.hasPhrase
            phraseAdded = w.phraseAdded
            unlockCount = w.unlockCount
            canMakePhrase = w.saved && HomeSessionStore.load()?.dek != nil
        } catch {
            say("Couldn’t load your devices — check your connection and try again.", error: true)
        }
    }

    public func remove(_ row: HomeDeviceRemoval.Row) async {
        guard !row.current, busyID == nil else { return }
        busyID = row.id
        defer { busyID = nil }
        do {
            let had = try await HomeSync.removeDevice(id: row.id)
            say(had ? "\(row.label) is removed. It needs approving again to open your spaces."
                    : "That device was already gone.", error: false)
        } catch {
            say(error.localizedDescription, error: true)
        }
        await load()
    }

    /// The web's startRemovePhrase guard, run BEFORE any confirm step: when
    /// the phrase is the only key in the vault, removing it would leave the
    /// spaces unopenable — say so instead of asking "it's really you" for a
    /// removal that can't happen. False = refused (the line is showing).
    public func phraseRemovable() -> Bool {
        guard unlockCount >= 2 else {
            say(PhraseError.lastWayInLine, error: true)
            return false
        }
        return true
    }

    /// Remove the phrase with a fresh proof (the host's confirm step got it).
    public func removePhrase(proof: String) async {
        guard busyID == nil else { return }
        busyID = "phrase"
        defer { busyID = nil }
        say("Removing…", error: false)
        do {
            try await HomeSync.removePhrase(proof: proof)
            say("Removed.", error: false)
        } catch let e as PhraseError {
            if e == .confirm || e == .wrongAccount { HomeCeremonyProof.drop() }
            say(e.removeMessage, error: true)
        } catch {
            say("Couldn’t remove it.", error: true)
        }
        await load()
    }

    /// 🤖 "Fix this" worked: the row and the line under the keys say so at once,
    /// without waiting for the list to be read again.
    func keyFixed(_ id: String) {
        passwordManager = passwordManager.map { $0.id == id ? .init(id: id, label: $0.label, opens: true) : $0 }
        keyStatus = LockoutCopy.t("keyfix.done")
        AccessibilityNotification.Announcement(LockoutCopy.t("keyfix.done")).post()
    }
    func clearKeyStatus() { keyStatus = nil }

    /// A success line after a sheet closes ("Your phrase is saved.").
    public func flash(_ s: String) { say(s, error: false) }

    private func say(_ s: String, error: Bool) {
        status = s
        statusIsError = error
    }

    /// "1 other way to unlock is set up, too." — pluralised and localised.
    nonisolated public static func othersLine(_ n: Int) -> String? {
        guard n > 0 else { return nil }
        return n == 1 ? "1 other way to unlock is set up, too."
            : "\(n.formatted()) other ways to unlock are set up, too."
    }
}
