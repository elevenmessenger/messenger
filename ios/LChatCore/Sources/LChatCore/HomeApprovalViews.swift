import SwiftUI

// 🤖 Unlock from another device: the approving side, one copy for iOS and the
// Mac. (The new device's side is UnlockScreen.) Each platform hosts it and
// supplies its own button styles, so it sits in its door geometry. All feedback is inline and occupies
// layout space; nothing floats. Copy lives in HomeApprovalCopy (tested),
// matching the web's wording. Design: the flow 7 mockup (2026-12-07).

/// 🤖 The approving device's screen of its own (an iOS sheet, a Mac window):
/// never a card inside the spaces list. Opening it on a waiting request
/// fetches the code straight away; then "Let this iPhone open your spaces?",
/// the code, Allow / Not me. A finished exchange closes itself after a beat
/// (the host's `onClose`).
///
/// `fixed`: the Mac window's shape. The icon and words start at the top, the
/// buttons sit at the bottom, and neither moves between states, so nothing
/// appears under the pointer.
public struct ApprovalScreen<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    @ObservedObject var inbox: ApprovalInbox
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    let fixed: Bool
    /// The Mac's window: the person pressed Tab in it. Until then no button can
    /// have the focus; left alone, macOS picks one by itself.
    let keyboard: Bool
    let onClose: () -> Void
    /// Allow has waited long enough to count (ApprovalInbox.allowWait).
    @State private var allowReady = false
    @AccessibilityFocusState private var codeFocused: Bool
    @FocusState private var choice: Choice?
    private enum Choice { case primary, secondary }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(inbox: ApprovalInbox, primaryStyle: Primary, secondaryStyle: Secondary, fixed: Bool = false,
                keyboard: Bool = true, onClose: @escaping () -> Void) {
        self.inbox = inbox
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
        self.fixed = fixed
        self.keyboard = keyboard
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: fixed ? 6 : 14) {
            if !fixed { Spacer(minLength: 0) }
            if inbox.hasRequest { exchange } else { nothing }
            if !fixed { Spacer(minLength: 0) }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .readableColors()
        .task {
            await inbox.checkInbox()
            await inbox.review()
        }
        // A request that turns up while the screen is open (opened from the
        // menu a moment early) starts the same way.
        .onChange(of: inbox.pending) { _, p in
            if p != nil { Task { await inbox.review() } }
        }
        #if os(macOS)
        .onChange(of: keyboard) { _, on in
            guard on else { return }
            let top: Choice = inbox.hasRequest && !view.primary.isEmpty ? .primary : .secondary
            Task { choice = top } // once the buttons can take it
        }
        #endif
        // Reopened on a code that was already up: Allow waits again.
        .onAppear { if inbox.state.phase == .comparing { inbox.codeAppeared() } }
        .task(id: inbox.state.phase) {
            switch inbox.state.phase {
            case .comparing:
                // The code first, never Allow: it's what there is to compare.
                // (A beat, so the code is there to focus. The Mac's window has
                // no focus to move; MacApprovalWindow says the code instead.)
                try? await Task.sleep(for: .milliseconds(100))
                codeFocused = true
                try? await Task.sleep(for: ApprovalInbox.allowWait)
                if !Task.isCancelled { allowReady = true }
            case .done:
                // Said once, then out of the way.
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled, inbox.state.phase == .done { onClose() }
            default:
                allowReady = false
            }
        }
    }

    private var view: HomeApprovalCopy.ApproverView {
        HomeApprovalCopy.approverView(inbox.state, askedAgain: inbox.newer != nil)
    }

    @ViewBuilder private var exchange: some View {
        let s = inbox.state
        let v = view
        if !typeSize.isAccessibilitySize { icon(for: s.phase) } // the room is for the words
        heading(v.title)
        if !v.note.isEmpty { note(v.note) }
        if fixed { Spacer(minLength: 0) }
        if s.phase == .comparing {
            VStack(spacing: 2) {
                Text(v.caption)
                    .font(.footnote)
                    .foregroundStyle(.quiet)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                ApprovalCodeText(code: s.code)
                    .accessibilityFocused($codeFocused)
            }
            .padding(.top, fixed ? 0 : 8)
        }
        if [.idle, .contributing, .revealing, .approving].contains(s.phase) {
            VStack(spacing: 8) {
                if reduceMotion {
                    Image(systemName: "ellipsis").foregroundStyle(.quiet).accessibilityHidden(true)
                } else {
                    ProgressView().accessibilityHidden(s.phase != .approving)
                }
                if s.phase != .approving {
                    Text(HomeApprovalCopy.gettingCode).font(.footnote).foregroundStyle(.quiet)
                }
            }
            .padding(.top, fixed ? 0 : 8)
        }
        if !v.footnote.isEmpty {
            Text(v.footnote)
                .font(.footnote)
                .foregroundStyle(.quiet)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: fixed ? 0 : 12)
        VStack(spacing: fixed ? 8 : 10) {
            if !v.primary.isEmpty {
                button(v.primary, primaryStyle, .primary) {
                    if s.phase == .expired { inbox.showNewer() } else { Task { await inbox.approve() } }
                }
                .opacity(s.phase == .comparing && !allowReady ? 0.55 : 1)
            }
            if !v.secondary.isEmpty {
                button(v.secondary, secondaryStyle, .secondary) {
                    if s.isActive || s.phase == .idle { inbox.decline() } else { onClose() }
                }
            }
        }
    }

    @ViewBuilder private var nothing: some View {
        if !typeSize.isAccessibilitySize { icon(for: .idle) }
        heading(HomeApprovalCopy.nothingAsking)
        note(HomeApprovalCopy.nothingAskingNote)
        if fixed {
            Spacer(minLength: 0)
            button("Close", secondaryStyle, .secondary, onClose)
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font((fixed ? Font.title3 : .title2).weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, fixed ? 6 : 0)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.quiet)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button<S: ButtonStyle>(_ title: String, _ style: S, _ which: Choice,
                                        _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(style)
        #if os(macOS)
        // Tab reaches it whatever "Keyboard navigation" is set to: it's the
        // only way to answer without a pointer, and Return never does.
        .focusable(keyboard, interactions: .edit)
        .focused($choice, equals: which)
        // Drawn here, so it's certain to show on a button that draws itself.
        .focusEffectDisabled()
        .overlay {
            if choice == which {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(ReadableColor.accentText, lineWidth: 2.5).padding(-4)
            }
        }
        .onKeyPress(.space) { act(); return .handled }
        #endif
    }

    private func icon(for phase: ApproverApproval.Phase) -> some View {
        let (name, tint): (String, Color) = switch phase {
        case .done: ("checkmark", .green)
        case .declined, .refused: ("lock.fill", .red)
        default: ("laptopcomputer.and.iphone", .accentColor)
        }
        return Image(systemName: name)
            .font(.system(size: fixed ? 22 : 26, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: fixed ? 52 : 64, height: fixed ? 52 : 64)
            .background(tint.opacity(0.14), in: Circle())
            .accessibilityHidden(true)
    }
}

/// The 6-digit code, grouped "123 456" for comparing by eye and read digit by
/// digit to VoiceOver. Scales with Dynamic Type; shrinks rather than wraps.
struct ApprovalCodeText: View {
    let code: String

    var body: some View {
        Text(HomeApproval.formatted(code))
            .font(.system(.largeTitle, design: .rounded).weight(.bold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .textSelection(.disabled)
            .accessibilityLabel(HomeApprovalCopy.spoken(code))
    }
}
