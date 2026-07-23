import Foundation

// 🤖 AppIdentity — the native half of the icon system (docs/icons.md): which
// mark an app wears in natively-rendered rows, headers, and pickers. Three
// kinds, mirroring the web exactly:
//
//   1. First-party apps → an SF Symbol (the table in docs/icons.md keeps the
//      web's Lucide glyph and the SF name in step).
//   2. Integration apps → the real brand mark, vendored as a monochrome
//      template PNG in Marks/ (brands have no SF Symbols; these are the same
//      SVGs web/static/logos.js carries, rasterized black-on-transparent so
//      the platform tints them like a symbol).
//   3. Everything else → emoji stays CONTENT, never chrome: a member-made
//      app or bot keeps its chosen glyph, and unmapped apps get the generic
//      grid symbol rather than the old "▦" text placeholder.
public enum AppIdentity {
    // SF Symbol per first-party app id — one row per docs/icons.md entry.
    // (welcome/setup are Eleven's own threads and wear ElevenBrand.icon; the
    // chat feed app never fronts a thread.)
    private static let symbols: [String: String] = [
        "todo": "checkmark.square",
        "remind": "alarm",
        "bookmarks": "bookmark",
        "poll": "chart.bar",
        "board": "rectangle.on.rectangle",
        "vault": "lock",
        "emoji": "face.smiling",
        "gif": "film",
        "admin": "wrench.adjustable",
        "appstudio": "puzzlepiece",
        "memory": "brain",
    ]

    // Brand-marked apps — the file in Marks/ (all six also exist on web in
    // logos.js; keep the two in step). The Integrations app ("connect") is a
    // capability, not a brand — it wears the plug, like the web.
    private static let marks: [String: String] = [
        "github": "github",
        "dnsimple": "dnsimple",
        "stripe": "stripe",
        "hubspot": "hubspot",
        "linear": "linear",
        "connect": "plug",
    ]

    /// The SF Symbol an app-thread's avatar renders, or nil when the app
    /// wears a brand mark (see mark(for:)) or isn't an app at all. Unmapped
    /// app ids get the generic grid — never the old "▦" text placeholder.
    public static func symbol(for appId: String?) -> String? {
        guard let id = appId else { return nil }
        if let s = symbols[id] { return s }
        // No generic fallback: AppIdentity is DECORATION keyed by registry id
        // (docs/native-apps.md Layer 1) — an app these tables don't know
        // renders its manifest glyph (the avatar call sites all pass it), so
        // a member app wears its own emoji, never a generic grid. Call sites
        // that NEED a symbol (iOS menus drop non-image Label icons) keep
        // their own ?? "square.grid.2x2".
        return nil
    }

    /// The vendored brand mark for an integration app, template-tinted by the
    /// caller. Cached — the PNGs are tiny and the rows re-render constantly.
    public static func mark(for appId: String?) -> PlatformImage? {
        guard let id = appId, let file = marks[id] else { return nil }
        if let cached = cache[id] { return cached }
        guard let url = Bundle.module.url(forResource: file, withExtension: "png", subdirectory: "Marks"),
              let data = try? Data(contentsOf: url),
              let image = PlatformImage(data: data) else { return nil }
        cache[id] = image
        return image
    }

    private nonisolated(unsafe) static var cache: [String: PlatformImage] = [:]
}
