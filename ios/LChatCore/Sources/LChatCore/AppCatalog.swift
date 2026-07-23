import Foundation

// 🤖 The native record of one registered app's manifest facts — the decode of
// appCatalogReport() (web/static/apps.js), the app-host protocol's catalogue
// (docs/native-apps.md). The web page is the only thing that can execute app
// JS across all three tiers (built-in, admin custom, member), so it reports
// every app's identity, places, presentation contract, and commands as plain
// JSON; native decodes that report here and drives its registry, pickers,
// surface routing, and composer typeahead from it — zero per-app native code.
// AppCatalogTests pins this decode against the shapes test/appcatalog.test.mjs
// pins on the web side: the two are the cross-platform contract.
public struct AppManifest: Codable, Equatable, Sendable, Identifiable {
    public struct Command: Codable, Equatable, Sendable {
        public var name: String
        public var desc: String
        public var args: String
        /// A local verb of the owning app's own thread (never offered
        /// elsewhere), vs a global command available in any chat.
        public var local: Bool
    }

    /// The app's registry name ("todo", "vault", a member app's name) — the
    /// identity every install event and app-thread name_blob carries.
    public var name: String
    public var title: String
    /// The web's emoji face — the universal fallback; native SF-symbol
    /// decoration keys off `name` and falls back to this, never to a blank.
    public var glyph: String
    /// One-line subtitle before first use ("Create a to-do list"). Optional
    /// on the wire: reports from instances still running the first bridge
    /// version don't carry it, and a missing field must not fail the decode.
    public var blurb: String?
    /// Where the app can live: any of "you" (personal), "chat" (per-group),
    /// "space" (space-wide).
    public var places: [String]
    public var listed: Bool
    public var quiet: Bool
    /// A member-built app (user content, sandbox-executed) — vs built-in or
    /// admin-installed custom.
    public var member: Bool
    /// Native chrome (docs/icons.md), declared in the app's own JS beside its
    /// web logo: the SF Symbols name this app's avatar renders ("" = none)…
    public var symbol: String?
    /// …or the vendored template asset (Marks/<name>.png) for brand apps.
    public var mark: String?
    /// The event that makes the app's content visible after an add (board's
    /// "board.open") — "" / missing = none. The add flows fire it right after
    /// groupapps.add lands, like the web's installGroupApp; without it the
    /// app is "silently present but empty" (board.js's own words).
    public var openEvent: String?
    /// The connected-service gate ("" / missing = ungated): the pickers hide
    /// an app whose service isn't in the space's connected set — DNSimple's
    /// app only "installs" once DNSimple is linked (the web's matchingApps
    /// rule). Optional on the wire: reports from earlier bridge versions
    /// don't carry it, and missing must read as ungated (their behaviour).
    public var requiresService: String?
    /// Whether the app has an openable surface (a render) — command-only
    /// apps (gif) get no sidebar/space-band row. Optional on the wire:
    /// reports from earlier bridge versions don't carry it; treat missing
    /// as "has one" (the safer default for rows).
    public var surface: Bool?
    // The presentation contract, pre-answered by the reporting page (the same
    // rules as appWantsChatView / appChatOnly / appDefaultView) so native
    // never re-derives it: companion = has a Chat view; chatOnly = ONLY a
    // Chat view; no companion = the app's render takes over the surface.
    public var companion: Bool
    public var chatOnly: Bool
    public var chatReadOnly: Bool
    /// "chat" | "interface" | "split" — the companion view to open first.
    public var defaultView: String
    /// The command the app-thread composer runs bare input through ("" = none).
    public var defaultCommand: String
    public var commands: [Command]

    public var id: String { name }
}

public enum AppCatalog {
    /// Decode one appCatalog() report (the JSON an evaluateJavaScript call
    /// returns). nil on undecodable input — a native shell must treat that as
    /// "no report", never as an empty app set. Per-record tolerant: ONE
    /// malformed manifest (a member app with an odd shape) must not poison
    /// the whole catalogue.
    public static func decode(reportJSON: Data) -> [AppManifest]? {
        struct Row: Decodable { let manifest: AppManifest? }
        guard let rows = try? JSONDecoder().decode([LenientManifest].self, from: reportJSON)
        else { return nil }
        return rows.compactMap(\.manifest)
    }

    // A wrapper whose init never throws: a record that doesn't decode becomes
    // nil (and is dropped) instead of failing the array.
    private struct LenientManifest: Decodable {
        let manifest: AppManifest?
        init(from decoder: Decoder) throws {
            manifest = try? AppManifest(from: decoder)
        }
    }

    // Parked per origin so pickers and routing have a catalogue before any
    // webview reports one this launch (and offline). Keychain, not a file:
    // member-app names/titles/commands are decrypted user content — the
    // server never learns the app set, so neither should disk plaintext
    // (the ThreadListSnapshot posture).
    private static func account(_ origin: String) -> String { "app-catalog|\(origin)" }

    public static func load(origin: String) -> [AppManifest]? {
        Keychain.load([AppManifest].self, account: account(origin))
    }

    /// Call off the main thread (Keychain writes aren't free).
    public static func save(origin: String, _ catalog: [AppManifest]) {
        Keychain.save(catalog, account: account(origin))
    }

    public static func clear(origin: String) {
        Keychain.clear(account: account(origin))
    }
}
