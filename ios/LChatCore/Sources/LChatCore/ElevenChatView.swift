import SwiftUI

// 🤖 The native surface for Eleven's onboarding conversations. The transcript
// renders through the CANONICAL components — MessageBubble for bubbles (same
// theme, reading size, selection, and look as every native feed), TypingBubble
// for the beat, and the feeds' exact action-line recipe — so this view adds
// only what's unique to a conversation: tappable chips and a composer pill
// built to the Mac feed composer's recipe. Logic lives in
// ElevenConversationModel/FlowEngine; this view only draws.
public struct ElevenChatView: View {
    @ObservedObject var model: ElevenConversationModel
    var theme: ChatTheme = .classic
    @State private var input = ""
    @FocusState private var focused: Bool
    @Environment(\.chatFontSize) private var fontSize
    @Environment(\.colorScheme) private var scheme

    public init(model: ElevenConversationModel, theme: ChatTheme = .classic) {
        self.model = model
        self.theme = theme
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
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
    }

    @ViewBuilder private func rowView(_ row: ElevenConversationModel.Row) -> some View {
        switch row.kind {
        case .eleven(let text):
            VStack(alignment: .leading, spacing: 6) {
                MessageBubble(message: bubbleMessage(row, text: text, mine: false),
                              showSender: theme.transcript, theme: theme)
                if let chips = row.chips {
                    FlowChipWrap(chips: chips, accent: theme.accent.resolved(scheme))
                        .padding(.leading, theme.transcript ? 44 : 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        case .mine(let text):
            MessageBubble(message: bubbleMessage(row, text: text, mine: true),
                          showSender: theme.transcript, theme: theme)
                .frame(maxWidth: .infinity, alignment: theme.transcript ? .leading : .trailing)
                .padding(.vertical, 2)
        case .action(let text):
            // The feeds' exact /me action-line recipe (NativeFeedView.row).
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
        }
    }

    private func bubbleMessage(_ row: ElevenConversationModel.Row, text: String, mine: Bool) -> ChatFeedModel.Message {
        ChatFeedModel.Message(id: row.seq, name: mine ? model.instance.screenName : "Eleven",
                              text: text, mine: mine, at: row.at, edited: false)
    }

    private var typingRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TypingBubble(theme: theme)
            Spacer()
        }
        .transition(.opacity)
    }

    // The Mac feed composer's pill recipe (NativeFeedView.composerRow), shared
    // here by both platforms: a plain field in a bordered pill on the panel
    // background, with the same send disc. A scripted question's inset field
    // label ("Your name:") sits INSIDE the pill before the text — the twin of
    // the web composer's .composer-label.
    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            fieldPill
            // A labelled ask's dismiss X (#1375) borrows the send disc's slot
            // while it's free — typing swaps Send back in, the exact feel of
            // the web's .composer-label-x.
            if model.composerLabel != nil && input.isEmpty {
                dismissAskButton
            } else {
                sendButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(askEscapeCatcher)
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 28))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, input.trimmingCharacters(in: .whitespaces).isEmpty
                    ? AnyShapeStyle(.gray.opacity(0.5))
                    : AnyShapeStyle(theme.accent.resolved(scheme)))
        }
        .buttonStyle(.plain)
        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
        .accessibilityLabel("Send")
        .padding(.bottom, 2)
    }

    // Back to a regular input without answering: quiet ink in the send disc's
    // exact geometry (28pt — comfortably over the 24pt floor). Escape is the
    // keyboard twin wherever a hardware keyboard exists — primarily the Mac.
    private var dismissAskButton: some View {
        Button(action: dismissAsk) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 28))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Dismiss question")
        .padding(.bottom, 2)
    }

    // Escape with text already typed still dismisses (the web's Escape branch
    // isn't gated on an empty field): while Send occupies the slot, a
    // zero-size stand-in carries the cancel action — never rendered, never a
    // focus stop. Exactly one cancel-action button exists at a time.
    @ViewBuilder private var askEscapeCatcher: some View {
        if model.composerLabel != nil && !input.isEmpty {
            Button(action: dismissAsk) { Color.clear }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .focusable(false)
                .accessibilityHidden(true)
        }
    }

    // Wave the question off: disarm the flow's waiter and drop the pill
    // (cancelAnswer clears label + hint), so the next plain message is an
    // ordinary message, never a swallowed answer — the parked step re-arms on
    // the next cold open, exactly like the web after a reload. Clearing the
    // label re-keys the field's .id (the AppKit recreate-on-prompt-change
    // dance), so the onChange handlers below hand focus back; the explicit
    // set covers the button tap itself stealing first responder on the Mac.
    private func dismissAsk() {
        model.cancelAnswer()
        DispatchQueue.main.async { focused = true }
    }

    // The bordered pill: optional inset label + the field (split out — one
    // expression here sends the type-checker into the weeds).
    private var fieldPill: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let label = model.composerLabel {
                insetLabel(label)
            }
            composerField
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 19, style: .continuous)
            .fill(.background))
        .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous)
            .strokeBorder(.quaternary, lineWidth: 1))
    }

    private func insetLabel(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .background(Capsule().fill(theme.accent.resolved(scheme)))
            .foregroundStyle(.white)
            .accessibilityHidden(true) // the field's label carries the words
    }

    private var fieldAccessibilityLabel: String {
        guard let label = model.composerLabel else { return "Message" }
        return label.trimmingCharacters(in: CharacterSet(charactersIn: ":： "))
    }

    private var composerField: some View {
        TextField(model.composerHint ?? "Message Eleven", text: $input, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: fontSize))
            .lineLimit(1...9)
            .focused($focused)
            .onSubmit(send)
            // A prompt change under an ACTIVE field editor wedges the
            // AppKit-backed field (caret blinks, keys ignored). Recreate
            // the field on each hint/label and hand focus straight back.
            .id("composer-" + (model.composerHint ?? "") + "|" + (model.composerLabel ?? ""))
            .onChange(of: model.composerHint) {
                DispatchQueue.main.async { focused = true }
            }
            .onChange(of: model.composerLabel) {
                DispatchQueue.main.async { focused = true }
            }
            .accessibilityLabel(fieldAccessibilityLabel)
    }

    private func send() {
        let text = input
        input = ""
        // Put the text back if the write didn't land, so it can be sent again
        // rather than vanishing (the web composer's rule — apps/chat.js). Only
        // when the field is still empty: the member may have started typing
        // the next thing while this one was in flight, and clobbering that
        // would be its own small betrayal.
        Task {
            guard await model.send(text) == false else { return }
            if input.isEmpty { input = text }
        }
    }
}

// A wrapping row of chips; each greys to its spent label once tapped or stale.
// Trailing chips (the quiet alternative path, e.g. the quick form) render in
// their own right-aligned row BELOW the others — the simplest correct twin of
// the web's end-of-row alignment; a step with no trailing chips renders through
// the exact pre-existing single-layout path, pixel-identical.
struct FlowChipWrap: View {
    let chips: [FlowChip]
    var accent: Color = .accentColor
    @Environment(\.chatFontSize) private var fontSize
    @State private var tapped: Set<UUID> = []
    @State private var beat = 0

    var body: some View {
        let leading = chips.filter { !$0.trailing }
        let trailing = chips.filter { $0.trailing }
        Group {
            if trailing.isEmpty {
                FlowLayoutHStack {
                    ForEach(chips) { chipButton($0) }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if !leading.isEmpty {
                        FlowLayoutHStack {
                            ForEach(leading) { chipButton($0) }
                        }
                    }
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        ForEach(trailing) { chipButton($0) }
                    }
                }
            }
        }
        // Staleness is a closure over engine state — re-read it on a slow beat.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                beat += 1
            }
        }
    }

    @ViewBuilder private func chipButton(_ chip: FlowChip) -> some View {
        // `beat < 0` is always false — it exists to make body READ the
        // beat so staleness re-evaluates, WITHOUT the identity-destroying
        // .id(beat) (which re-created subtrees every 500ms and fought
        // the composer's field editor for first responder).
        let spent = tapped.contains(chip.id) || chip.isStale() || beat < 0
        Button {
            guard !spent else { return }
            tapped.insert(chip.id)
            chip.run()
        } label: {
            Text(spent ? (chip.spentLabel ?? chip.label) : chip.label)
                .font(.system(size: max(12, fontSize - 2)))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(spent ? AnyShapeStyle(.quaternary.opacity(0.4))
                                                 : AnyShapeStyle(accent.opacity(0.14))))
                .foregroundStyle(spent ? Color.secondary : accent)
        }
        .buttonStyle(.plain)
        .disabled(spent)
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
