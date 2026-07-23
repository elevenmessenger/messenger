import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// 🤖 AppIdentity — the native half of the icon system (docs/icons.md): which
// mark an app wears in natively-rendered rows, headers, and pickers. Three
// kinds, mirroring the web exactly:
//
//   1. First-party apps → an SF Symbol.
//   2. Integration apps → the real brand mark, vendored as a monochrome
//      template PNG in Marks/ (brands have no SF Symbols; these are the same
//      SVGs web/static/logos.js carries, rasterized black-on-transparent so
//      the platform tints them like a symbol).
//   3. Everything else → emoji stays CONTENT, never chrome: a member-made
//      app or bot keeps its chosen glyph (the avatar call sites all pass it).
//
// WHICH symbol or mark an app wears is not native knowledge anymore: each
// app declares it in its own JS spec beside its web `logo` (`symbol:` /
// `mark:`, carried by the manifest report — docs/native-apps.md). AppRegistry
// pushes the decoration snapshot here on every catalogue load, the bundled
// seed included, so nothing hand-kept can drift; this file only RENDERS
// (name → SF Symbol string, asset key → vendored template image).
public enum AppIdentity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var symbols: [String: String] = [:]
    nonisolated(unsafe) private static var markKeys: [String: String] = [:]

    /// The registry's feed (seed at init, live reports after): app id →
    /// declared SF Symbol / mark asset. Merged, new values winning — several
    /// spaces' registries share this one decoration surface.
    static func updateDecoration(symbols s: [String: String], marks m: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        symbols.merge(s) { _, new in new }
        markKeys.merge(m) { _, new in new }
    }

    /// The SF Symbol an app-thread's avatar renders, or nil when the app
    /// wears a brand mark (see mark(for:)) or declared none. No generic
    /// fallback: an app with no declared chrome renders its manifest glyph
    /// (the avatar call sites all pass it), so a member app wears its own
    /// emoji, never a generic grid. Call sites that NEED a symbol (iOS menus
    /// drop non-image Label icons) keep their own ?? "square.grid.2x2".
    public static func symbol(for appId: String?) -> String? {
        guard let id = appId else { return nil }
        lock.lock()
        let name = symbols[id]
        lock.unlock()
        // Member apps can declare a symbol too (their manifest, like a
        // built-in's) — but a name this OS can't resolve must fall back to
        // the glyph, never render a blank. Resolution is cached; the rows
        // re-render constantly.
        guard let name else { return nil }
        return resolvable(name) ? name : nil
    }

    private static func resolvable(_ name: String) -> Bool {
        lock.lock()
        if let known = resolvableCache[name] {
            lock.unlock()
            return known
        }
        lock.unlock()
        #if canImport(UIKit)
        let ok = UIImage(systemName: name) != nil
        #else
        let ok = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #endif
        lock.lock()
        resolvableCache[name] = ok
        lock.unlock()
        return ok
    }

    nonisolated(unsafe) private static var resolvableCache: [String: Bool] = [:]

    /// The vendored brand mark for an integration app, template-tinted by the
    /// caller. The app names its asset (manifest `mark`); only assets that
    /// actually ship in Marks/ render — a custom app naming one it wishes it
    /// had simply falls back to its glyph. Cached — the PNGs are tiny and the
    /// rows re-render constantly.
    public static func mark(for appId: String?) -> PlatformImage? {
        guard let id = appId else { return nil }
        lock.lock()
        let file = markKeys[id]
        lock.unlock()
        guard let file else { return nil }
        if let cached = cache[id] { return cached }
        guard let url = Bundle.module.url(forResource: file, withExtension: "png", subdirectory: "Marks"),
              let data = try? Data(contentsOf: url),
              let image = PlatformImage(data: data) else { return nil }
        cache[id] = image
        return image
    }

    private nonisolated(unsafe) static var cache: [String: PlatformImage] = [:]
}
