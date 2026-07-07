import SwiftUI

// The feed's colour language, lifted verbatim from web/static/style.css's theme
// variables so native bubbles match the web feed pixel-for-pixel. One hard-coded
// theme for now — "classic", the web default — with the same light/dark pairs
// the CSS light-dark() calls carry. Real theme support (following the instance's
// chosen theme, reported by the webview) plugs in here later: it's one more
// ChatTheme value, not a redesign.
public struct ChatTheme: Sendable {
    // One CSS light-dark() pair, resolved against the SwiftUI color scheme.
    public struct Pair: Sendable {
        public let light: Color
        public let dark: Color
        public func resolved(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? dark : light
        }
    }

    public let bubbleMe: Pair
    public let bubbleMeInk: Pair
    public let bubbleThem: Pair
    public let bubbleThemInk: Pair
    public let accent: Pair
    public let panel: Pair    // --panel: the feed's surface
    public let sidebar: Pair  // --sidebar: the thread list's surface

    // style.css [data-theme="classic"].
    public static let classic = ChatTheme(
        bubbleMe: Pair(light: Color(hex: 0x5666F0), dark: Color(hex: 0x5666F0)),
        bubbleMeInk: Pair(light: .white, dark: .white),
        bubbleThem: Pair(light: Color(hex: 0xEEF0F6), dark: Color(hex: 0x2A2E38)),
        bubbleThemInk: Pair(light: Color(hex: 0x1C2333), dark: Color(hex: 0xE7E9F0)),
        accent: Pair(light: Color(hex: 0x5666F0), dark: Color(hex: 0x7D8BFF)),
        panel: Pair(light: Color(hex: 0xFFFFFF), dark: Color(hex: 0x1D2026)),
        sidebar: Pair(light: Color(hex: 0xF8F9FC), dark: Color(hex: 0x1A1D22))
    )
}

extension Color {
    /// Color from a 0xRRGGBB literal — how the CSS hex values are transcribed.
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
