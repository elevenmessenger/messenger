import SwiftUI

// 🤖 CardView — the native renderer for the card schema (Card.swift; web twin
// web/static/cards.js renderCard). Shared leaf view, per-platform container:
// MessageBubble mounts it wherever a message carries a valid card, on iOS and
// Mac alike. Anything that reaches here already normalized — render never
// validates, so it can never disagree with the contract.

public struct CardView: View {
    public let card: Card

    public init(card: Card) { self.card = card }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(card.blocks.enumerated()), id: \.offset) { _, block in
                CardBlockView(block: block)
            }
        }
        .padding(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
        .frame(maxWidth: 480, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.gray.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.gray.opacity(0.25), lineWidth: 1)
        )
    }
}

struct CardBlockView: View {
    let block: CardBlock

    var body: some View {
        switch block {
        case .heading(let text, let sub):
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.system(size: 16, weight: .bold))
                if let sub {
                    Text(sub).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        case .text(let text):
            Text(text).font(.system(size: 14))
        case .item(let text, let source, let url):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let url, let dest = URL(string: url) {
                    Link(text, destination: dest)
                        .font(.system(size: 14))
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(text)
                        .font(.system(size: 14))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let source {
                    Text(source.uppercased())
                        .font(.system(size: 10, weight: .medium))
                        .kerning(0.4)
                        .foregroundStyle(.secondary)
                }
            }
        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(item).font(.system(size: 14))
                    }
                }
            }
        case .kv(let rows):
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(row.key).font(.system(size: 13)).foregroundStyle(.secondary)
                        Text(row.value).font(.system(size: 13)).monospacedDigit()
                    }
                }
            }
        case .divider:
            Divider()
        case .section(let title, let blocks):
            VStack(alignment: .leading, spacing: 6) {
                if let title {
                    Text(title.uppercased())
                        .font(.system(size: 11, weight: .semibold))
                        .kerning(0.5)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
                    CardBlockView(block: inner)
                }
            }
        case .chips(let chips):
            // Chips wrap like the web's flex row; a simple HStack suffices for
            // the ≤4 chips the schema allows.
            HStack(spacing: 8) {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                    if let dest = URL(string: chip.url) {
                        Link(chip.label, destination: dest)
                            .font(.system(size: 13))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().strokeBorder(Color.gray.opacity(0.35), lineWidth: 1))
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}
