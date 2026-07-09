import SwiftUI

// 🤖 The native surface for Eleven's onboarding conversations: bubbles from
// Eleven, the member's answers, ✓ action lines, tappable chips, a typing
// beat, and a plain composer — all SwiftUI, shared by iOS and the Mac. The
// conversation logic lives in ElevenConversationModel/FlowEngine; this view
// only draws.
public struct ElevenChatView: View {
    @ObservedObject var model: ElevenConversationModel
    @State private var input = ""
    @FocusState private var focused: Bool

    public init(model: ElevenConversationModel) {
        self.model = model
    }

    // Eleven wears the app icon (web: welcome.js avatar "/static/icon-192.png");
    // the canonical PNG ships in the package (Icons/, per the each-surface-
    // embeds-its-own-copy convention in CLAUDE.md).
    static let elevenIcon: PlatformImage? = {
        guard let url = Bundle.module.url(forResource: "icon-192", withExtension: "png", subdirectory: "Icons"),
              let data = try? Data(contentsOf: url) else { return nil }
        return PlatformImage(data: data)
    }()

    @ViewBuilder static var elevenAvatar: some View {
        if let icon = elevenIcon {
            #if os(macOS)
            Image(nsImage: icon).resizable().frame(width: 28, height: 28).clipShape(Circle())
            #else
            Image(uiImage: icon).resizable().frame(width: 28, height: 28).clipShape(Circle())
            #endif
        } else {
            Text("🕚")
                .font(.system(size: 15))
                .frame(width: 28, height: 28)
                .background(Circle().fill(.quaternary.opacity(0.6)))
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.rows.isEmpty && model.ready {
                            Text("This is the start of your chat with Eleven.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 24)
                        }
                        ForEach(model.rows) { row in
                            rowView(row)
                        }
                        if model.typing {
                            typingRow.id("typing")
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .onChange(of: model.rows.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom") }
                }
                .onChange(of: model.typing) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom") }
                }
            }
            composer
        }
        #if os(macOS)
        .background(Color(nsColor: .textBackgroundColor))
        #endif
    }

    @ViewBuilder private func rowView(_ row: ElevenConversationModel.Row) -> some View {
        switch row.kind {
        case .eleven(let text):
            HStack(alignment: .bottom, spacing: 8) {
                Self.elevenAvatar
                VStack(alignment: .leading, spacing: 6) {
                    Text(text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.quaternary.opacity(0.55)))
                    if let chips = row.chips {
                        chipsRow(chips)
                    }
                }
                Spacer(minLength: 40)
            }
        case .mine(let text):
            HStack {
                Spacer(minLength: 40)
                Text(text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(.white)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.accentColor))
            }
        case .action(let text):
            Label(text, systemImage: "checkmark")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 2)
        }
    }

    private func chipsRow(_ chips: [FlowChip]) -> some View {
        // Chips wrap under the bubble; a tapped/stale chip greys out (spent).
        FlowChipWrap(chips: chips)
    }

    private var typingRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Self.elevenAvatar
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    TypingDot(index: i)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.quaternary.opacity(0.55)))
            Spacer()
        }
        .transition(.opacity)
    }

    private var composer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                TextField(model.composerHint ?? "Message Eleven", text: $input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.borderless)
                .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func send() {
        let text = input
        input = ""
        Task { await model.send(text) }
    }
}

// A wrapping row of chips; each greys to its spent label once tapped or stale.
struct FlowChipWrap: View {
    let chips: [FlowChip]
    @State private var tapped: Set<UUID> = []
    @State private var beat = 0

    var body: some View {
        FlowLayoutHStack {
            ForEach(chips) { chip in
                let spent = tapped.contains(chip.id) || chip.isStale()
                Button {
                    guard !spent else { return }
                    tapped.insert(chip.id)
                    chip.run()
                } label: {
                    Text(spent ? (chip.spentLabel ?? chip.label) : chip.label)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(spent ? AnyShapeStyle(.quaternary.opacity(0.4))
                                                         : AnyShapeStyle(Color.accentColor.opacity(0.14))))
                        .foregroundStyle(spent ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(spent)
            }
        }
        // Staleness is a closure over engine state — re-read it on a slow beat.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                beat += 1
            }
        }
        .id(beat)
    }
}

// A minimal wrapping layout (chips can outgrow one line).
struct FlowLayoutHStack: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowH + 6
                rowH = 0
            }
            x += size.width + 6
            rowH = max(rowH, size.height)
        }
        return CGSize(width: width, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowH + 6
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + 6
            rowH = max(rowH, size.height)
        }
    }
}

private struct TypingDot: View {
    let index: Int
    @State private var up = false
    var body: some View {
        Circle()
            .fill(.secondary)
            .frame(width: 6, height: 6)
            .offset(y: up ? -3 : 1)
            .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)
                .delay(Double(index) * 0.15), value: up)
            .onAppear { up = true }
    }
}
