import SwiftUI

// 🤖 Unlock from another device: the two shared surfaces, one copy for iOS
// and the Mac (each platform hosts them and supplies its own button styles,
// so they sit in its door geometry). All feedback is inline and occupies
// layout space; nothing floats. Copy lives in HomeApprovalCopy (tested),
// matching the web's wording. Design: the flow 7 mockup (2026-12-07).

/// The new device's live exchange: a heading and line per phase, then the
/// code with "They match" / "They don't match". The host owns the start
/// button ("Unlock from another device" / "Ask again") so it can sit among
/// its other ways to unlock.
public struct ApprovalRequestPanel<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    @ObservedObject var model: ApprovalRequester
    let deviceNoun: String
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    @AccessibilityFocusState private var matchFocused: Bool

    public init(model: ApprovalRequester, deviceNoun: String, primaryStyle: Primary, secondaryStyle: Secondary) {
        self.model = model
        self.deviceNoun = deviceNoun
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
    }

    public var body: some View {
        let s = model.state
        let title = HomeApprovalCopy.requesterTitle(s)
        let line = HomeApprovalCopy.requesterLine(s, busy: model.busyNote, deviceNoun: deviceNoun,
                                                  stopped: model.stopped)
        VStack(spacing: 12) {
            if !title.isEmpty {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if !line.isEmpty {
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if s.phase == .waiting || s.phase == .claiming || model.starting || (s.phase == .comparing && s.confirmed) {
                ProgressView()
            }
            if s.phase == .comparing {
                ApprovalCodeText(code: s.code)
                    .padding(.vertical, 6)
                if !s.confirmed {
                    Button(HomeApprovalCopy.codesMatch) { model.confirmCodesMatch() }
                        .buttonStyle(primaryStyle)
                        .accessibilityFocused($matchFocused)
                    Button(HomeApprovalCopy.codesDontMatch) { model.codesDontMatch() }
                        .buttonStyle(secondaryStyle)
                }
            }
            if s.phase == .waiting {
                Button("Cancel") { model.cancel() }
                    .buttonStyle(.borderless)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        // The code arriving is the moment to act — take VoiceOver to it.
        .onChange(of: s.phase) { _, phase in
            if phase == .comparing { matchFocused = true }
        }
    }
}

/// 🤖 The approving device's screen of its own (an iOS sheet, a Mac sheet or
/// window): never a card inside the spaces list. Opening it on a waiting
/// request fetches the code straight away; then "Let this iPhone open your
/// spaces?", the code, Allow / Not me. A finished exchange closes itself
/// after a beat (the host's `onClose`).
public struct ApprovalScreen<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    @ObservedObject var inbox: ApprovalInbox
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    let onClose: () -> Void
    @AccessibilityFocusState private var primaryFocused: Bool

    public init(inbox: ApprovalInbox, primaryStyle: Primary, secondaryStyle: Secondary,
                onClose: @escaping () -> Void) {
        self.inbox = inbox
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if inbox.hasRequest { exchange } else { nothing }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .task {
            await inbox.checkInbox()
            await inbox.review()
        }
        // A request that turns up while the screen is open (opened from the
        // menu a moment early) starts the same way.
        .onChange(of: inbox.pending) { _, p in
            if p != nil { Task { await inbox.review() } }
        }
        .onChange(of: inbox.state.phase) { _, phase in
            // The code arriving is the decision moment: take VoiceOver there.
            if phase == .comparing { primaryFocused = true }
            // Said once, then out of the way.
            if phase == .done {
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if inbox.state.phase == .done { onClose() }
                }
            }
        }
    }

    @ViewBuilder private var exchange: some View {
        let s = inbox.state
        let v = HomeApprovalCopy.approverView(s)
        icon(for: s.phase)
        Text(v.title)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        if !v.note.isEmpty {
            Text(v.note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        if s.phase == .comparing {
            VStack(spacing: 2) {
                Text(v.caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ApprovalCodeText(code: s.code)
            }
            .padding(.top, 8)
        }
        if [.idle, .contributing, .revealing, .approving].contains(s.phase) {
            ProgressView()
                .padding(.top, 8)
        }
        if !v.footnote.isEmpty {
            Text(v.footnote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 12)
        VStack(spacing: 10) {
            if !v.primary.isEmpty {
                Button(v.primary) { Task { await inbox.approve() } }
                    .buttonStyle(primaryStyle)
                    .accessibilityFocused($primaryFocused)
            }
            if !v.secondary.isEmpty {
                Button(v.secondary) {
                    if s.isActive || s.phase == .idle { inbox.decline() } else { onClose() }
                }
                .buttonStyle(secondaryStyle)
            }
        }
    }

    @ViewBuilder private var nothing: some View {
        icon(for: .idle)
        Text(HomeApprovalCopy.nothingAsking)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
        Text(HomeApprovalCopy.nothingAskingNote)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func icon(for phase: ApproverApproval.Phase) -> some View {
        let (name, tint): (String, Color) = switch phase {
        case .done: ("checkmark", .green)
        case .declined, .refused: ("lock.fill", .red)
        default: ("laptopcomputer.and.iphone", .accentColor)
        }
        return Image(systemName: name)
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 64, height: 64)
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
