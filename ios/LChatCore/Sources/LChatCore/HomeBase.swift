import Foundation

// 🤖 Where "home" is. Production (https://home.elevenmessenger.com) is the only
// answer a Release build can give — the override below compiles out entirely —
// but Debug builds (device installs, simulators, Mac dev alts) may aim at the
// dev clone (https://home.dev.elevenmessenger.com) so native sign-in and vault
// sync can be exercised without touching real accounts. Resolution order:
//
//   1. LCHAT_HOME_BASE in the process environment (an Xcode scheme, a
//      simctl/devicectl launch, a shell `open` of a Mac build), then
//   2. the `home_base_override` string in standard UserDefaults — on Mac alts
//      that's per-bundle-id, which is exactly right: each alt keeps its own
//      aim (`defaults write com.elevenmessenger.messenger.mac.alt-<slug>
//      home_base_override https://home.dev.elevenmessenger.com`), then
//   3. production.
//
// Resolved ONCE per launch so every surface — HomeClient, the ceremony's rpID,
// the browser-handoff links, HomeSessionStore's scoping — agrees for the whole
// run; changing the override means relaunching (matching how the ClickLab
// default is read).
public enum HomeBase {
    public static let production = URL(string: "https://home.elevenmessenger.com")!

    /// The resolved base every home surface builds URLs from.
    public static let url: URL = resolve()

    /// The WebAuthn relying-party id — the base's host, which is what the
    /// production default always was. An overridden base's ceremonies bind to
    /// ITS host (the dev clone serves its own AASA; the Debug entitlements
    /// carry the extra webcredentials association).
    public static var rpID: String { url.host ?? "home.elevenmessenger.com" }

    /// A per-base suffix for scoping stored home state ("" on production, so
    /// existing sessions keep their account name). The dev home has entirely
    /// separate accounts, so a session minted against one base must never be
    /// replayed against another — HomeSessionStore appends this to its
    /// Keychain account to keep them apart.
    public static var storageSuffix: String {
        guard url != production else { return "" }
        let host = url.host ?? "?"
        return url.port.map { "#\(host):\($0)" } ?? "#\(host)"
    }

    private static func resolve() -> URL {
        #if DEBUG
        if let url = normalize(ProcessInfo.processInfo.environment["LCHAT_HOME_BASE"]) {
            return url
        }
        if let url = normalize(UserDefaults.standard.string(forKey: "home_base_override")) {
            return url
        }
        #endif
        return production
    }

    #if DEBUG
    /// Accept a full URL or a bare host (https assumed); reject anything a
    /// URLRequest couldn't use, so a typo'd default falls back to production
    /// rather than wedging every home call.
    private static func normalize(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme), url.host != nil else { return nil }
        return url
    }
    #endif
}
