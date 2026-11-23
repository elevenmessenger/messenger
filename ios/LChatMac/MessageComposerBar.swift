import LChatCore
import SwiftUI

// Attachments staged on the draft: picked → uploading (spinner) → ready.
// Several can ride one message, like the web's pending list. File scope:
// NativeFeedView owns the upload pipeline that fills these; MessageComposerBar
// renders them as chips.
struct Staged: Identifiable {
    let id = UUID()
    let name: String
    let isImage: Bool
    var preview: PlatformImage? // image picks show a real thumbnail (web-style)
    var progress = 0.0          // request-body bytes sent, 0…1
    var attachment: Attachment? // nil while the encrypt+upload is in flight
}

// The chat composer as ONE instantiable view — extracted from NativeFeedView
// so the docked reply-thread pane can mount a SECOND composer, with its own
// draft and typeahead, beside the main bar. The bar owns only what is
// genuinely composer-internal (caret, measured field height, the typeahead);
// everything code outside the composer reaches — the draft (startEdit writes
// it), focus (pane switches claim/release it), reply/edit staging (thread
// open/close, ⌘R), the staged uploads (the window drop zone feeds them), the
// command host — stays with the container and arrives as bindings/values/
// closures, so a second instance is just a second container state set.
//
// The two presentation knobs (the thread-pane spec §6):
// - fixedReply: nil = the MAIN bar — user-armed reply/edit banners. Non-nil =
//   a pane bar: the reply target derives fresh at send time (inside the
//   container's onSend), so no reply banner and no cancel-✕ render here.
// - allowCommands: false = no slash-command typeahead — "/" text sends
//   verbatim (the container's onSend skips command routing and passes no
//   panel). @mention and :emoji: completion still work.
struct MessageComposerBar<Panel: View>: View {
    let model: ChatFeedModel
    let theme: ChatTheme
    let fixedReply: (() -> ReplyRef?)?
    let allowCommands: Bool
    let placeholder: String
    // The container's pane-visibility + reveal gates the focus handlers key
    // off — every opened instance's pane stays mounted hidden (RootView's
    // ZStack), so only the on-screen bar may claim first responder.
    let isActive: Bool
    // …and which bar takes the caret when the APP comes forward, which is not
    // the same question: with a thread pane open the channel bar stands down
    // from claiming on open/reveal (isActive false — the pane owns the caret
    // there), yet regaining the app must still land in the CHANNEL's box, not
    // the thread's (Paul, 2026-08-29). Exactly one bar per screen says true.
    let focusOnActivate: Bool
    let settled: Bool
    let formatAsYouType: Bool
    @AppStorage(EmojiSkinTone.preferenceKey) private var emojiSkinTone = EmojiSkinTone.standard.rawValue
    // Typeahead inputs (the web shell.js typeaheadItems' arguments).
    let roster: [RosterEntry]
    let myUserId: String
    let hasBot: Bool
    let appCommands: [(name: String, desc: String)]
    let hostRows: [CommandRow]
    let mentionAvatar: (String) -> AvatarSource?
    // Container-owned composer state (written from outside the bar — see the
    // header comment).
    @Binding var draft: String
    @Binding var composerFocused: Bool
    // Programmatic edits (typeahead splice, panel inserts) act on the view via
    // the controller, so the caret survives them. Container-held: the command
    // host's sink inserts through it.
    let controller: MacComposerController
    let staged: [Staged]
    let sendQueued: Bool
    let replyTo: ReplyRef?
    let editingID: Int64?
    let routeNotice: String?
    let busyText: String?
    // Actions the container supplies — the send path, the staging pipeline
    // and the command host stay with it (they reach thread/instance state).
    let onSend: () -> Void
    let onPickFiles: (() -> Void)?      // nil hides the "+" (default-command threads)
    let onUnstage: (Staged) -> Void
    let onCancelReply: () -> Void
    let onCancelEdit: () -> Void
    let onDraftChanged: (String) -> Void // typing beat + "/" host pre-warm
    let onEscapeFallback: () -> Bool     // the container's next Escape layer (command panel)
    // Whether THIS bar's banner ✕ carries the Escape key equivalent
    // (.cancelAction). Two bars can show banners at once (channel + docked
    // pane), and two cancelAction buttons would race on AppKit's
    // key-equivalent walk — so the container hands the key to exactly one:
    // the bar whose field has focus, the channel bar when focus is in
    // neither (today's single-bar behaviour).
    let ownsCancelKey: Bool
    // ↑ on an empty draft edits the latest editable message in THIS bar's
    // SCOPE — the channel feed, or the docked pane's thread — so the
    // container finds it and stages the edit; returns whether it did.
    let onEditLatest: () -> Bool
    let onStagePaste: ((NSPasteboard) -> Bool)?
    let onStageDrop: ((NSPasteboard) -> Bool)?
    // The container's command-panel slot, between the typeahead and the
    // banners (the main bar mounts the command-host webview here; a
    // commands-off bar passes an EmptyView).
    let panel: Panel

    // ---- bar-owned state ----------------------------------------------------
    // The caret as a UTF-16 offset into `draft` — real caret tracking for the
    // typeahead (the old TextField could only assume caret-at-end).
    @State private var composerCaret = 0
    // The field's measured height (1–9 lines), pushed by the field on every
    // content/width/font change — SwiftUI never re-asks a representable.
    // The field's measured height, once it has reported one. Until then the
    // band is exactly as tall as an empty field will measure — never a guess
    // the measurement then corrects (MacComposerField.oneLineHeight).
    @State private var measuredComposerHeight: CGFloat?
    private var composerHeight: CGFloat {
        measuredComposerHeight ?? MacComposerField.oneLineHeight(fontSize: chatFontSize)
    }
    // The active typeahead: the token under the caret + its ranked candidates.
    @State private var taToken: ComposerToken?
    @State private var taItems: [TypeaheadItem] = []
    @State private var taIndex = 0

    @EnvironmentObject private var app: MacAppState
    @Environment(\.chatFontSize) private var chatFontSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            panel
            if fixedReply == nil, let replyTo {
                composerBanner("Replying to \(replyTo.name ?? "")",
                               detail: replyTo.snippet,
                               cancelLabel: "Cancel reply") { onCancelReply() }
            }
            if editingID != nil {
                composerBanner("Editing message", detail: nil,
                               cancelLabel: "Cancel edit") { onCancelEdit() }
            }
            VStack(spacing: 0) {
                // A default command's push-back ("when should I remind you?")
                // — inline above the composer, occupying layout, never floating.
                if let routeNotice {
                    Text(routeNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }
                composerRow
                // Transient feedback only (downloads, upload errors) — no
                // permanent status line.
                if let busyText {
                    Text(busyText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(4)
                }
            }
            .frame(maxWidth: .infinity)
            // iMessage-style: a within-window frost (FrostedBand) — matches the
            // chat stream's surface exactly at rest (blurring the same window
            // background it sits on) while messages scrolling underneath ghost
            // through the glass. Only the input row wears it — the typeahead/
            // banners above stay transparent floaters.
            .background(FrostedBand())
        }
        // The typeahead is a drop-UP that OVERLAYS the feed, never a row in
        // this stack. This whole VStack is the bottom safeAreaInset's content,
        // which SHRINKS the feed's scroll view — and the strip is one row per
        // candidate, re-ranked on every keystroke, so `/t` → `/th` → `/thr`
        // moved the entire transcript a row at a time as the list narrowed.
        // Transparent was not enough: transparent still occupies layout.
        // Web parity — style.css `.typeahead` is absolutely positioned against
        // `.composer-float`, a zero-height anchor at the top of the composer
        // stack, for exactly this reason. (The staged-attachment strip stays in
        // flow on purpose, on both platforms: floating THAT covered tappable
        // things at the feed's bottom edge.)
        //
        // The alignment-guide flip is the whole trick: aligned `.top`, the
        // overlay reports its own BOTTOM as its top edge, so it sits directly
        // above the band and rises with it — a reply banner arming or a photo
        // staging pushes the strip up, with no height measured anywhere.
        // .topLEADING, and the width claimed explicitly: measured off-screen, a
        // plain `.top` overlay centres its child on the band and lets it take
        // its ideal width, where the in-flow VStack (alignment: .leading) gave
        // it the full width, left-aligned. Without both of these the card
        // floats centred and narrow instead of tracking the composer's edges.
        .overlay(alignment: .topLeading) {
            // The guide flip MUST sit outside the conditional. Measured
            // off-screen: a guide set on a view INSIDE an `if` never reaches
            // the overlay — the overlay aligns the _ConditionalContent
            // container and reads its default `.top`, so the card was laid out
            // with its top on the band's top and ran down over the composer
            // and off the bottom of the window. Outside the `if` it shifts by
            // the card's full height (measured: 360…458 vs 262…360 for a 98pt
            // card over a band at 360…400).
            typeaheadDropUp
                .alignmentGuide(.top) { $0[.bottom] }
        }
        .onChange(of: draft) { _, text in
            refreshTypeahead()
            onDraftChanged(text)
        }
        // Caret moves (clicks / arrows) can enter or leave a token with the
        // text unchanged — re-check, like the web composer's keyup handler.
        .onChange(of: composerCaret) { _, _ in refreshTypeahead() }
        // The thread's live command rows landing re-ranks an open "/" menu —
        // this stands in for the direct refreshTypeahead() the container's
        // command-host sink used to make when the state all lived together.
        .onChange(of: emojiSkinTone) { _, _ in refreshTypeahead() }
        .onChange(of: hostRows) { _, _ in refreshTypeahead() }
    }

    // The token under the REAL caret (MacComposerField tracks it). The field
    // reports UTF-16, the tokenizer speaks Characters — convert at the
    // boundary, exactly as the iOS screens do.
    // The typeahead card, or nothing. Split out so the drop-up's alignment
    // guide can be applied OUTSIDE this conditional (see the overlay above).
    @ViewBuilder private var typeaheadDropUp: some View {
        if !taItems.isEmpty, let token = taToken {
            TypeaheadStrip(items: taItems, selected: taIndex,
                           mentionAvatar: mentionAvatar) { pick($0, token: token) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
        }
    }

    private func refreshTypeahead() {
        let utf16 = min(max(composerCaret, 0), draft.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: draft)
        let charCaret = draft.distance(from: draft.startIndex, to: idx)
        taToken = composerToken(draft, caret: charCaret)
        // A commands-off bar never menus a "/" draft — the text sends
        // verbatim, matching the web pane composer (cfg.commands:false).
        if !allowCommands, taToken?.kind == .command { taToken = nil }
        taItems = taToken.map {
            typeaheadItems($0, roster: roster, myUserId: myUserId, hasBot: hasBot,
                           appCommands: appCommands, displayNames: model.senderNames,
                           rows: hostRows)
        } ?? []
        taIndex = 0
    }

    // Accept a candidate: splice it over the token (trigger → caret), exactly
    // like the web's acceptTypeahead.
    private func pick(_ item: TypeaheadItem, token: ComposerToken) {
        // Splice trigger → caret, PRESERVING the tail after the caret (the old
        // TextField assumed caret-at-end and dropped it). Characters → UTF-16
        // at the boundary; the field edits itself via the controller, so the
        // caret lands right after the insert.
        let chars = Array(draft)
        let utf16 = min(max(composerCaret, 0), draft.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: draft)
        let charCaret = draft.distance(from: draft.startIndex, to: idx)
        let start = min(token.start, chars.count)
        let end = min(max(charCaret, start), chars.count)
        let head = String(chars[0..<start])
        let span = String(chars[start..<end])
        controller.insert(item.insert, replacingUTF16: NSRange(
            location: (head as NSString).length, length: (span as NSString).length))
        taToken = nil
        taItems = []
        composerFocused = true
    }

    // The staged attachments, Messages-style: INSIDE the input pill, above
    // the text, so the attachment and its caption visibly travel as one
    // message. Images show a real rounded thumbnail with the ✕ overlapping
    // its corner and the upload ring over the middle; files keep a pill.
    private var stagedChips: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(staged) { s in
                if let preview = s.preview {
                    imageChip(s, preview: preview)
                } else {
                    pillChip(s)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func imageChip(_ s: Staged, preview: PlatformImage) -> some View {
        ZStack {
            Image(platform: preview)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            if s.attachment == nil {
                uploadRing(s.progress)
                    .frame(width: 26, height: 26)
            }
        }
        // Video thumbs wear a small play badge so they read as clips.
        .overlay(alignment: .bottomLeading) {
            if !s.isImage {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .padding(4)
            }
        }
        .overlay(alignment: .topTrailing) { unstageButton(s).offset(x: 7, y: -7) }
        .padding(.top, 7) // room for the overlapping ✕
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }

    private func pillChip(_ s: Staged) -> some View {
        HStack(spacing: 6) {
            if s.attachment == nil {
                uploadRing(s.progress).frame(width: 15, height: 15)
            } else {
                Text(fileIcon(s.name)).font(.system(size: 15))
            }
            Text(s.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
            unstageButton(s)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Capsule().fill(.primary.opacity(0.06)))
        .frame(maxWidth: 200)
    }

    private func uploadRing(_ progress: Double) -> some View {
        ZStack {
            Circle().stroke(.white.opacity(0.45), lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.03, progress))
                .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.1), value: progress)
        }
        .shadow(color: .black.opacity(0.4), radius: 2)
    }

    private func unstageButton(_ s: Staged) -> some View {
        Button {
            onUnstage(s)
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 15))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .gray)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(s.name)")
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // The web composer's "+": stage photos and allowlisted documents.
            // The container passes nil in a default-command thread (To-do) —
            // text-only surface, matching the web and iOS composers.
            if let onPickFiles {
                Button(action: onPickFiles) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 28)) // same weight as the send button
                        // Messages.app: a real glyph on the disc — white in
                        // dark mode, dark grey in light — not the knocked-out
                        // transparent plus the monochrome fill gave.
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(scheme == .dark ? Color.white : Color(white: 0.3),
                                         .tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Attach files")
                .padding(.bottom, 4)
            }
            // ONE pill around attachments and text, the Messages read: what's
            // staged and what's typed are visibly the same message.
            VStack(alignment: .leading, spacing: 0) {
                if !staged.isEmpty {
                    stagedChips
                }
                // The NSTextView-backed field (MacComposerField): a real caret —
                // mid-text typeahead, Shift/⌥+Return newlines AT the caret (#819),
                // caret-preserving splices — and the base the rich stages of #890
                // build on. Plain text at this stage. Typeahead keys route through
                // the handlers: ↑↓ move, Tab/Return accept, Esc dismisses — Return
                // falls through to send when no menu is up; ↑ on an empty draft
                // edits the last message.
                MacComposerField(
                    text: $draft,
                    focused: $composerFocused,
                    height: Binding(get: { composerHeight }, set: { measuredComposerHeight = $0 }),
                    caret: $composerCaret,
                    placeholder: placeholder,
                    fontSize: chatFontSize, // the feed's reading size, like the web composer
                    // Queued behind an upload = the message is committed; editing
                    // what's about to auto-send would race it.
                    isDisabled: sendQueued,
                    formatAsYouType: formatAsYouType,
                    controller: controller,
                    onSend: onSend,
                    onMoveUp: {
                        if !taItems.isEmpty {
                            taIndex = (taIndex + taItems.count - 1) % taItems.count
                            return true
                        }
                        if draft.isEmpty, editingID == nil { return onEditLatest() }
                        return false
                    },
                    onMoveDown: {
                        guard !taItems.isEmpty else { return false }
                        taIndex = (taIndex + 1) % taItems.count
                        return true
                    },
                    onAccept: {
                        guard !taItems.isEmpty, let token = taToken else { return false }
                        pick(taItems[taIndex], token: token)
                        return true
                    },
                    onEscape: {
                        if !taItems.isEmpty {
                            taToken = nil
                            taItems = []
                            return true
                        }
                        // Deeper Escape layers belong to the container (the
                        // main bar peels an open command panel here, before
                        // its reply/edit banners).
                        return onEscapeFallback()
                    },
                    onStagePaste: onStagePaste,
                    onStageDrop: onStageDrop
                )
                    // The field's height is pushed by the field itself (measured
                    // 1–9 lines) — SwiftUI never re-asks a representable when only
                    // its content changes.
                    .frame(height: composerHeight)
                    // Claim the row's full width (the + and send buttons keep
                    // their fixed sizes) — without this the HStack centres a
                    // short pill around the representable's measured width.
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    // Regaining the app drops the caret into the message box, the
                    // same courtesy the webview shell extends (focusComposer) —
                    // but ONLY from the pane actually on screen (every instance's
                    // pane stays mounted at opacity 0, and their writes were
                    // stealing focus from the visible composer), never over an
                    // open ⌘K palette (its own handler re-asserts its field), and
                    // from the CHANNEL's bar rather than an open thread's
                    // (focusOnActivate — you come back to the conversation, not
                    // to the reply you were parked in).
                    .onReceive(NotificationCenter.default.publisher(
                        for: NSApplication.didBecomeActiveNotification)) { _ in
                        guard focusOnActivate, !app.showPalette else { return }
                        DispatchQueue.main.async {
                            if !app.showPalette { composerFocused = true }
                        }
                    }
                    // Focus on open — asserted again a beat later AND when the
                    // feed reveals: a FocusState write in onAppear races the
                    // freshly-inserted (still invisible) field and loses.
                    .onAppear {
                        guard isActive else { return }
                        composerFocused = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            if isActive { composerFocused = true }
                        }
                    }
                    .onChange(of: settled) { _, isSettled in
                        if isSettled, isActive { composerFocused = true }
                    }
            }
            // The web composer: a bordered pill on the panel background,
            // not a filled grey field.
            .background(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(.background))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 1))
            Button(action: onSend) {
                if sendQueued {
                    // Queued behind an in-flight upload — the web's .send-waiting.
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(hasContent ? AnyShapeStyle(Color.accentColor)
                                                    : AnyShapeStyle(.tertiary))
                }
            }
            .buttonStyle(.plain)
            .disabled(!hasContent)
            .accessibilityLabel("Send")
            .padding(.bottom, 4)
        }
        // Messages.app gives the input pill real breathing room below — the
        // old 6pt read as cramped against the window edge.
        .padding(EdgeInsets(top: 8, leading: 10, bottom: 12, trailing: 10))
    }

    // The container's send path keeps its own twin (fireQueuedSend) — both
    // read the same draft + staged, so they can't disagree.
    private var hasContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty
    }

    private func composerBanner(_ title: String, detail: String?, cancelLabel: String,
                                onCancel: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(ownsCancelKey ? .cancelAction : nil)
            .accessibilityLabel(cancelLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Opaque panel card: the banner floats over the feed since the inset
        // lost its .bar slab, and messages/typing showed straight through it.
        // A stroked edge, NOT a shadow — a shadow inside safeAreaInset made
        // the hosted scroll content vanish entirely on macOS.
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(theme.panel.resolved(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(.primary.opacity(0.10)))
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }
}
