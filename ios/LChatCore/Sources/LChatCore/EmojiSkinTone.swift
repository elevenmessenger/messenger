import Foundation

/// A local app preference shared by all spaces, applied only when choosing new
/// emoji. Explicit tones and existing message/reaction content are preserved.
public enum EmojiSkinTone: String, CaseIterable {
    case standard, light, mediumLight, medium, mediumDark, dark
    public static let preferenceKey = "emojiSkinTone"

    public static var preferred: Self {
        #if os(macOS)
        Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .standard
        #else
        .standard
        #endif
    }

    public var title: String {
        switch self {
        case .standard: return "Default (yellow)"
        case .light: return "Light"
        case .mediumLight: return "Medium-light"
        case .medium: return "Medium"
        case .mediumDark: return "Medium-dark"
        case .dark: return "Dark"
        }
    }

    private var modifier: Unicode.Scalar? {
        switch self {
        case .standard: return nil
        case .light: return "🏻"
        case .mediumLight: return "🏼"
        case .medium: return "🏽"
        case .mediumDark: return "🏾"
        case .dark: return "🏿"
        }
    }

    public func applying(to text: String) -> String {
        guard let modifier else { return text }
        return text.map { character in
            let scalars = Array(character.unicodeScalars)
            // Multi-person sequences need explicit combinations, not a modifier
            // on every person (families, for example, do not support that).
            guard !scalars.contains(where: { $0.properties.isEmojiModifier }),
                  scalars.filter({ $0.properties.isEmojiModifierBase }).count == 1 else {
                return String(character)
            }
            var result = String.UnicodeScalarView()
            var inserted = false
            for scalar in scalars {
                if inserted && scalar.value == 0xFE0F { inserted = false; continue }
                result.append(scalar)
                inserted = scalar.properties.isEmojiModifierBase
                if inserted { result.append(modifier) }
            }
            return String(result)
        }.joined()
    }

    /// Validate a toned reaction while retaining its exact glyph for removal.
    public static func reactionBase(_ emoji: String) -> String {
        String(String.UnicodeScalarView(emoji.unicodeScalars.filter { !$0.properties.isEmojiModifier }))
    }
}
