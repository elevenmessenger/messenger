import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// 🤖 Text a person can read, for the locked and approval screens (WCAG 2.2 AA:
// 4.5 to 1 for text this size). The system's grey is 3.4 to 1 on a white iPhone
// screen and 3.9 on a Mac's; the accent is 4 to 1, as text or behind white
// text, and less on a grey button. `.readableColors()` on a screen swaps in the
// ones below for links, door buttons and `.quiet` text inside it; the rest of
// the app keeps the system's.

extension View {
    /// Links, door buttons and `.quiet` text inside read at 4.5 to 1 or better.
    /// A sheet needs its own.
    public func readableColors() -> some View {
        tint(ReadableColor.accentText).environment(\.readableColors, true)
    }
}

/// `.secondary` in views other screens use too: readable on the ones that ask.
/// (Setting a second level with foregroundStyle(_:_:) doesn't reach text that
/// says `.secondary` for itself; measured.)
struct QuietStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.readableColors ? ReadableColor.secondary : .secondary
    }
}

extension ShapeStyle where Self == QuietStyle {
    static var quiet: QuietStyle { QuietStyle() }
}

extension EnvironmentValues {
    /// Inside `.readableColors()`: for button styles, which choose their own.
    @Entry public var readableColors = false
}

public enum ReadableColor {
    /// Smaller print. In the dark the system's own passes.
    public static let secondary = dynamic { dark, contrast in
        dark ? system(.secondary) : Shade(0, 0, 0, contrast ? 0.75 : 0.62)
    }
    /// The accent as text: on the page, or on a grey button.
    public static let accentText = dynamic { dark, _ in
        system(.accent).toward(dark ? .white : .black, until: 4.6, against: dark ? darkButton : lightButton)
    }
    /// Red text: something that can't be undone.
    public static let danger = dynamic { dark, _ in
        system(.red).toward(dark ? .white : .black, until: 4.6, against: dark ? darkButton : lightPage)
    }
    /// The accent behind white text.
    public static let accentFill = dynamic { _, _ in system(.accent).toward(.black, until: 4.6, against: .white) }

    /// The least helpful things accent text sits on: the iPhone's grey button,
    /// on a white page and on a dark sheet. (The Mac's is nearer the page.)
    static let lightButton = Shade(233 / 255, 233 / 255, 235 / 255), darkButton = Shade(57 / 255, 57 / 255, 61 / 255)
    /// Behind a grouped list.
    static let lightPage = Shade(242 / 255, 242 / 255, 247 / 255)

    /// One sRGB colour, and the WCAG sums on it.
    struct Shade: Equatable {
        var r: Double, g: Double, b: Double, a: Double
        init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }
        static let black = Shade(0, 0, 0), white = Shade(1, 1, 1)

        private func mixed(_ other: Shade, _ part: Double) -> Shade {
            Shade(r + (other.r - r) * part, g + (other.g - g) * part, b + (other.b - b) * part)
        }
        private var luminance: Double {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(on back: Shade) -> Double {
            let (x, y) = (back.mixed(self, a).luminance, back.luminance)
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        /// As little of `end` as it takes; the person's own accent can be any colour.
        func toward(_ end: Shade, until ratio: Double, against back: Shade) -> Shade {
            stride(from: 0, to: 1, by: 0.01).lazy.map { mixed(end, $0) }.first { $0.contrast(on: back) >= ratio } ?? end
        }
    }

    private enum System { case secondary, accent, red }

    #if canImport(UIKit)
    private static func dynamic(_ pick: @escaping @Sendable (_ dark: Bool, _ contrast: Bool) -> Shade) -> Color {
        Color(uiColor: UIColor { traits in
            var s = Shade.black
            traits.performAsCurrent { s = pick(traits.userInterfaceStyle == .dark, traits.accessibilityContrast == .high) }
            return UIColor(red: s.r, green: s.g, blue: s.b, alpha: s.a)
        })
    }
    /// The app's accent from its assets, never `Color.accentColor`: UIKit answers
    /// that with the tint, which on these screens is `accentText`. Working out
    /// `accentText` then asked for itself until the app ran out of stack.
    private static var appAccent: UIColor { UIColor(named: "AccentColor") ?? .systemBlue }
    private static func system(_ which: System) -> Shade {
        let color = (which == .accent ? appAccent : which == .red ? .systemRed : .secondaryLabel).resolvedColor(with: .current)
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 1)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return Shade(r, g, b, a)
    }
    #else
    private static func dynamic(_ pick: @escaping @Sendable (_ dark: Bool, _ contrast: Bool) -> Shade) -> Color {
        Color(nsColor: NSColor(name: nil) { look in
            let found = look.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            var s = Shade.black
            look.performAsCurrentDrawingAppearance {
                s = pick([.darkAqua, .accessibilityHighContrastDarkAqua].contains(found),
                         [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua].contains(found))
            }
            return NSColor(srgbRed: s.r, green: s.g, blue: s.b, alpha: s.a)
        })
    }
    private static func system(_ which: System) -> Shade {
        guard let c = (which == .accent ? NSColor.controlAccentColor : which == .red ? .systemRed : .secondaryLabelColor).usingColorSpace(.sRGB) else { return .black }
        return Shade(c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }
    #endif
}
