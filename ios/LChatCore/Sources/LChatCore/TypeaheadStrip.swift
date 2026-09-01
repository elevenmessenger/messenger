import SwiftUI

// The typeahead menu above the composer — a shared leaf view (like
// MessageBubble) rendering the candidates ComposerTypeahead ranks: command
// name + description, emoji glyph + :code:, or mention name. The container
// owns the keyboard (↑↓ / Tab / Return / Esc) and the splice; rows also pick
// on click. Mirrors the web's .ta-item rows.
public struct TypeaheadStrip: View {
    public let items: [TypeaheadItem]
    public let selected: Int
    public let theme: ChatTheme
    /// Where a mention row's photo lives (the member's instance-key-encrypted
    /// avatar blob) — nil/absent falls back to the coloured-initial circle.
    public let mentionAvatar: ((_ userId: String) -> AvatarSource?)?
    public let onPick: (TypeaheadItem) -> Void

    @Environment(\.colorScheme) private var scheme

    public init(items: [TypeaheadItem], selected: Int,
                theme: ChatTheme = .classic,
                mentionAvatar: ((String) -> AvatarSource?)? = nil,
                onPick: @escaping (TypeaheadItem) -> Void) {
        self.items = items
        self.selected = selected
        self.theme = theme
        self.mentionAvatar = mentionAvatar
        self.onPick = onPick
    }

    /// The tallest the card gets before it scrolls — the web's
    /// `.typeahead { max-height: 216px }` (style.css). A bare ":" or "@" ranks
    /// dozens of candidates, and an uncapped card covers the conversation it is
    /// floating over.
    private static let maxHeight: CGFloat = 216

    public var body: some View {
        // Capped BUT hugging: a ScrollView is greedy in its scroll axis, so
        // `.frame(maxHeight:)` alone gives a full 216pt card for two
        // candidates (measured off-screen: 228pt for 2 rows and for 10).
        // `.fixedSize(vertical:)` sizes it to its content first, and the frame
        // then clamps — 2 rows → 69pt, 10 rows → 228pt.
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        Button {
                            onPick(item)
                        } label: {
                            row(item)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(i == selected ? theme.accent.resolved(scheme).opacity(0.18) : .clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                    }
                }
            }
            .frame(maxHeight: Self.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            // Keep the ↑↓ selection in view once the list scrolls — the web's
            // scrollIntoView({block:"nearest"}) on every index move. A nil
            // anchor is SwiftUI's "scroll the least that works".
            .onChange(of: selected) { _, i in
                guard items.indices.contains(i) else { return }
                proxy.scrollTo(items[i].id, anchor: nil)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.background))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }

    @ViewBuilder private func row(_ item: TypeaheadItem) -> some View {
        switch item {
        // Row type sizes mirror the web's .ta-item (15px lines, 13px
        // descriptions, 20px emoji in a 24px slot) — welcoming, not cramped.
        case .command(let name, let desc):
            HStack(spacing: 8) {
                Text(name).font(.system(size: 15, weight: .semibold))
                Text(desc).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
        case .emoji(let glyph, let code):
            HStack(spacing: 8) {
                Text(glyph)
                    .font(.system(size: 20))
                    .frame(width: 24)
                Text(":" + code + ":").font(.system(size: 15)).foregroundStyle(.secondary)
            }
        case .mention(let name, let userId, let display):
            HStack(spacing: 8) {
                MentionAvatar(name: display, source: mentionAvatar?(userId))
                Text(display).font(.system(size: 15, weight: .medium))
                // I call them something else — say whose @name will insert.
                if display != name {
                    Text(name).font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
        }
    }

    // A member's face for the row: their decrypted profile photo, or the
    // coloured-initial circle (deterministic hue from the name, so it's the
    // same colour every render — the web's avatar fallback).
    private struct MentionAvatar: View {
        let name: String
        let source: AvatarSource?

        @State private var image: PlatformImage?

        var body: some View {
            ZStack {
                if let image {
                    Image(platform: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Circle().fill(Color(hue: Self.hue(name), saturation: 0.55, brightness: 0.78))
                    Text(name.first.map { String($0).uppercased() } ?? "?")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 26, height: 26)
            .clipShape(Circle())
            .task(id: source?.blobID) {
                guard let source else { return }
                if let hit = BlobImageLoader.shared.cached(source.blobID,
                                                           maxPixel: avatarImageMaxPixel) {
                    image = hit
                    return
                }
                image = await BlobImageLoader.shared.image(source, maxPixel: avatarImageMaxPixel)
            }
        }

        // djb2 % 360 — the same stable-hue trick the Mac rail uses.
        private static func hue(_ s: String) -> Double {
            var h: UInt64 = 5381
            for b in s.utf8 { h = (h &* 33) &+ UInt64(b) }
            return Double(h % 360) / 360.0
        }
    }
}
