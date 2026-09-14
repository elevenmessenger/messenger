import SwiftUI

// Shared native palettes mirror web/static/style.css. Gather also opts into
// a transcript layout; the other presets retain the classic bubble structure.
public struct ChatTheme: Sendable {
    // One CSS light-dark() pair, resolved against the SwiftUI color scheme.
    public struct Pair: Sendable {
        public let light: Color
        public let dark: Color
        public func resolved(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? dark : light
        }
    }

    /// Opt-in transcript layout; the existing presets keep their bubbles.
    public var transcript = false

    /// Extra leading within message paragraphs, separate from feed row spacing.
    public var messageLineSpacing: CGFloat = 2

    /// Compact native chat rows with smaller avatars and one-line previews.
    public var compactChatList = false
    public var chatListIcons = false
    public var chatListPreviews = true
    public var chatListTimestamps = true
    public var groupedChatList = false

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

    // The web's other themes, transcribed from their [data-theme] blocks.
    public static let litRoom = ChatTheme(
        bubbleMe: Pair(light: Color(hex: 0xFFB23E), dark: Color(hex: 0xFFB23E)),
        bubbleMeInk: Pair(light: Color(hex: 0x3A2412), dark: Color(hex: 0x2A1808)),
        bubbleThem: Pair(light: Color(hex: 0xF1ECE4), dark: Color(hex: 0x2F2329)),
        bubbleThemInk: Pair(light: Color(hex: 0x2A211B), dark: Color(hex: 0xF4E9DC)),
        accent: Pair(light: Color(hex: 0xF0A93C), dark: Color(hex: 0xFFB23E)),
        panel: Pair(light: Color(hex: 0xFFF8F0), dark: Color(hex: 0x241A1E)),
        sidebar: Pair(light: Color(hex: 0xFBF1E6), dark: Color(hex: 0x1F161A))
    )

    public static let lagoon = ChatTheme(
        bubbleMe: Pair(light: Color(hex: 0x0E827E), dark: Color(hex: 0x16B3AD)),
        bubbleMeInk: Pair(light: .white, dark: Color(hex: 0x042220)),
        bubbleThem: Pair(light: Color(hex: 0xFFFFFF), dark: Color(hex: 0x123634)),
        bubbleThemInk: Pair(light: Color(hex: 0x123A3A), dark: Color(hex: 0xD8EFEC)),
        accent: Pair(light: Color(hex: 0xB85840), dark: Color(hex: 0xFF8A6A)),
        panel: Pair(light: Color(hex: 0xF3FBFA), dark: Color(hex: 0x0C2A29)),
        sidebar: Pair(light: Color(hex: 0xE7F6F4), dark: Color(hex: 0x082523))
    )

    public static let sunny = ChatTheme(
        bubbleMe: Pair(light: Color(hex: 0x2C7AB0), dark: Color(hex: 0x3AA0E8)),
        bubbleMeInk: Pair(light: .white, dark: Color(hex: 0x04243A)),
        bubbleThem: Pair(light: Color(hex: 0xFFFFFF), dark: Color(hex: 0x2E2616)),
        bubbleThemInk: Pair(light: Color(hex: 0x3A2F1C), dark: Color(hex: 0xF6ECD6)),
        accent: Pair(light: Color(hex: 0xFFC62E), dark: Color(hex: 0xFFC62E)),
        panel: Pair(light: Color(hex: 0xFFFAF0), dark: Color(hex: 0x241D12)),
        sidebar: Pair(light: Color(hex: 0xFFF4DF), dark: Color(hex: 0x1F190F))
    )

    public static let linen = ChatTheme(
        bubbleMe: Pair(light: Color(hex: 0x647686), dark: Color(hex: 0x7D94A8)),
        bubbleMeInk: Pair(light: .white, dark: Color(hex: 0x0C1217)),
        bubbleThem: Pair(light: Color(hex: 0xFBF9F4), dark: Color(hex: 0x2A2823)),
        bubbleThemInk: Pair(light: Color(hex: 0x33302A), dark: Color(hex: 0xECE7DD)),
        accent: Pair(light: Color(hex: 0x647686), dark: Color(hex: 0x93A8BA)),
        panel: Pair(light: Color(hex: 0xF5F1EA), dark: Color(hex: 0x211F1B)),
        sidebar: Pair(light: Color(hex: 0xECE6DC), dark: Color(hex: 0x1C1B17))
    )

    public static let gather = ChatTheme(
        transcript: true,
        messageLineSpacing: 5,
        compactChatList: true,
        chatListIcons: true,
        chatListPreviews: false,
        chatListTimestamps: false,
        groupedChatList: true,
        bubbleMe: Pair(light: Color(hex: 0xEBE6F6), dark: Color(hex: 0x373043)),
        bubbleMeInk: Pair(light: Color(hex: 0x292630), dark: Color(hex: 0xEAE7EF)),
        bubbleThem: Pair(light: Color(hex: 0xF1EEF5), dark: Color(hex: 0x302C37)),
        bubbleThemInk: Pair(light: Color(hex: 0x292630), dark: Color(hex: 0xEAE7EF)),
        accent: Pair(light: Color(hex: 0x7560C5), dark: Color(hex: 0xAF9BE9)),
        panel: Pair(light: .white, dark: Color(hex: 0x201F25)),
        sidebar: Pair(light: Color(hex: 0xF6F4F9), dark: Color(hex: 0x1B1921))
    )

    /// The picker's catalog and the settings lookup.
    public static let presets: [(id: String, title: String)] = {
        var items: [(id: String, title: String)] = [
            ("classic", "Classic"), ("litroom", "Lit Room"), ("lagoon", "Lagoon"),
            ("sunny", "Sunny"), ("linen", "Linen"),
        ]
        // The native transcript containers are currently implemented on Mac.
        #if os(macOS)
        items.append(("gather", "Gather"))
        #endif
        return items
    }()

    public static func named(_ id: String) -> ChatTheme {
        switch id {
        case "gather": return .gather
        case "litroom": return .litRoom
        case "lagoon": return .lagoon
        case "sunny": return .sunny
        case "linen": return .linen
        default: return .classic
        }
    }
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
