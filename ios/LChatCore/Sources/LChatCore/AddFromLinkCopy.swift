import Foundation

// 🤖 The add-from-link sheets' words (iOS AddFromLinkConfirm + Mac
// AddFromLinkSheet), kept in ONE place so the two platforms can't drift —
// and so the promise the copy makes is tested against the account state it
// describes. The load-bearing rule: a space joined while NOT signed in to
// Eleven lives only on that device (HomeSync.pushSoon no-ops without a
// session), so signed-out copy must never claim it syncs. Signing in is the
// default path; joining anonymously is the deliberate "…" choice, and it
// passes through an in-between warning first (withoutSigningIn*).
//
// Vocabulary rule for everything here: no "passkey", no "backup" — the member
// hears about their Eleven account and unlocking their spaces, never the
// mechanism. 🤖 And a space goes by its NAME, never its address (SpaceNaming):
// callers pass the name the destination's own branding reports
// (InviteSpacePreview), or "" when it isn't known — then the copy says "a
// space" / "this space", never a host.

/// Where the member's Eleven account stands for this device — what decides
/// the sheet's copy and whether sign-in leads.
public enum AddLinkAccountState: Equatable {
    /// A full session: the joined space syncs to the account right away.
    case signedIn
    /// Signed in through an identity door (Apple / email / OIDC) against an
    /// account whose saved spaces are still locked: the join proceeds, and
    /// the sync lands once the member unlocks (the unlock's vault merge
    /// pushes device-only spaces up).
    case sealed
    /// No session at all — whatever joins stays on this device alone.
    case signedOut

    public init(sessionExists: Bool, sessionSealed: Bool) {
        if !sessionExists { self = .signedOut } else { self = sessionSealed ? .sealed : .signedIn }
    }
}

public enum AddFromLinkCopy {
    /// "You opened an invite for Family." — or "…to a space." when unnamed.
    static func opened(_ spaceName: String) -> String {
        spaceName.isEmpty ? "You opened an invite to a space." : "You opened an invite for \(spaceName)."
    }

    /// The confirm card's heading: "Join Family?", else "Add this space?".
    public static func title(spaceName: String) -> String {
        spaceName.isEmpty ? "Add this space?" : "Join \(spaceName)?"
    }

    /// The confirm card's explanation line under the heading.
    /// `device` is the platform's own noun ("iPhone", "iPad", "Mac").
    public static func body(spaceName: String, device: String, state: AddLinkAccountState) -> String {
        switch state {
        case .signedIn:
            return "\(opened(spaceName)) It joins this \(device) and syncs to your Eleven account."
        case .sealed:
            return "\(opened(spaceName)) It joins this \(device), and syncs to your Eleven account once you unlock your spaces."
        case .signedOut:
            return "\(opened(spaceName)) It joins this \(device) only — you're not signed in to Eleven."
        }
    }

    /// The Mac's paste form, before a valid link is in the field (no space
    /// to name yet).
    public static func pasteBody(device: String, state: AddLinkAccountState) -> String {
        switch state {
        case .signedIn:
            return "Paste an invite link — the space joins this \(device) and syncs to your Eleven account."
        case .sealed:
            return "Paste an invite link — the space joins this \(device), and syncs to your Eleven account once you unlock your spaces."
        case .signedOut:
            return "Paste an invite link — the space joins this \(device) only."
        }
    }

    /// The sign-in-first card's line: why signing in leads.
    public static func signInFirstBody(spaceName: String) -> String {
        "\(opened(spaceName)) Sign in to Eleven first, and this space stays with you on all your devices."
    }

    /// The same, on the Mac's paste form before a link is in the field.
    public static let signInFirstPasteBody =
        "Paste an invite link, then sign in to Eleven — your spaces stay with you on all your devices."

    /// The "…" menu's one choice, and the in-between step it opens.
    public static let continueWithoutSigningIn = "Continue without signing in"
    public static let withoutSigningInTitle = "Continue without signing in?"
    public static func withoutSigningInBody(spaceName: String, device: String) -> String {
        let space = spaceName.isEmpty ? "this space" : spaceName
        return "Without signing in, your access to \(space) lives only on this \(device). If you lose it, you'll need a new invite to get back in."
    }
    public static let signInInstead = "Sign in instead"

    /// 🤖 The card for an invite to a space this device is ALREADY in (flow 4,
    /// review P0-6): it opens the space as you rather than claiming a second
    /// membership. The invite may still turn out to be a chat link (opens
    /// that chat) or a co-admin link (promotes you) — the button covers both.
    public static func alreadyInTitle(space: String) -> String { "You're already in \(space)" }
    public static func alreadyInBody(name: String) -> String {
        name.isEmpty
            ? "Opening this link takes you there as yourself — it never adds you a second time."
            : "You're in as \(name). Opening this link takes you there as yourself — it never adds you a second time."
    }
    public static func alreadyInOpen(space: String) -> String { "Open \(space)" }

    /// VoiceOver label for the "…" (ellipsis) menu button.
    public static let moreOptionsLabel = "More options"

    // ---- 🤖 adding from a link by hand (the join-loss fixes) ---------------

    /// The first-run screen once signed in with nothing on this device: say
    /// it's a real sign-in (not a signed-out screen) and point at the
    /// add-from-a-link field right beneath. Replaces the old dead end, "Join
    /// a space in your browser first."
    public static let signedInEmpty = "Signed in. No spaces saved yet. Got an invite link? Add it here."
    /// The same, when the account's saved spaces are locked on this device.
    public static let signedInLocked = "Signed in. Unlock your spaces, or add one from an invite link."

    /// The paste affordance itself (iOS's field + Paste button; the menus'
    /// item that opens it).
    public static let addFromLinkTitle = "Add from a link"
    public static let fieldLabel = "Invite link"
    public static let fieldPrompt = "Paste an invite link"
    public static let continueButton = "Continue"
    /// Signed out on the first-run screen, the field folds behind this.
    public static let haveALink = "Have an invite link?"
}
