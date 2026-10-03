import SwiftUI

// 🤖 Approve from a device you already use — the two shared surfaces, one
// copy for iOS and the Mac (each platform hosts them and supplies its own
// primary button style, so they sit in its door geometry). All feedback is
// inline and occupies layout space; nothing floats. Copy lives in
// HomeApprovalCopy (tested), matching the web's wording.

/// The new device's live exchange: the status line, the code, "The codes
/// match", and Cancel. The host owns the start button ("Approve from a device
/// you already use" / "Ask again") so it can sit among its sign-in doors.
public struct ApprovalRequestPanel<Primary: ButtonStyle>: View {
    @ObservedObject var model: ApprovalRequester
    let deviceNoun: String
    let primaryStyle: Primary
    @AccessibilityFocusState private var matchFocused: Bool

    public init(model: ApprovalRequester, deviceNoun: String, primaryStyle: Primary) {
        self.model = model
        self.deviceNoun = deviceNoun
        self.primaryStyle = primaryStyle
    }

    public var body: some View {
        let s = model.state
        let line = HomeApprovalCopy.requesterLine(s, busy: model.busyNote, deviceNoun: deviceNoun)
        VStack(spacing: 12) {
            if !line.isEmpty {
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if s.phase == .comparing {
                ApprovalCodeText(code: s.code)
                if !s.confirmed {
                    Button(HomeApprovalCopy.codesMatch) { model.confirmCodesMatch() }
                        .buttonStyle(primaryStyle)
                        .accessibilityFocused($matchFocused)
                }
            }
            if s.phase == .claiming || model.starting {
                ProgressView()
            }
            if s.isLive, s.phase != .claiming {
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

/// The approving device's card: "A device is asking to open your spaces" →
/// Review → the code and "Approve this iPhone?" → Approve / Decline. Renders
/// nothing while there's no request.
public struct ApprovalInboxCard<Primary: ButtonStyle>: View {
    @ObservedObject var inbox: ApprovalInbox
    let primaryStyle: Primary
    @AccessibilityFocusState private var primaryFocused: Bool

    public init(inbox: ApprovalInbox, primaryStyle: Primary) {
        self.inbox = inbox
        self.primaryStyle = primaryStyle
    }

    public var body: some View {
        if inbox.hasRequest {
            let v = HomeApprovalCopy.approverView(inbox.state)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(v.title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if !v.note.isEmpty {
                            Text(v.note)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if inbox.state.phase == .comparing {
                    ApprovalCodeText(code: inbox.state.code)
                        .frame(maxWidth: .infinity)
                }
                if [.contributing, .revealing, .approving].contains(inbox.state.phase) {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                HStack(spacing: 12) {
                    if !v.secondary.isEmpty {
                        Button(v.secondary) { inbox.decline() }
                            .buttonStyle(.bordered)
                    }
                    if !v.primary.isEmpty {
                        Button(v.primary) {
                            Task {
                                if inbox.state.phase == .idle { await inbox.review() } else { await inbox.approve() }
                            }
                        }
                        .buttonStyle(primaryStyle)
                        .accessibilityFocused($primaryFocused)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(14)
            .background(Color.accentColor.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35)))
            .accessibilityElement(children: .contain)
            // The code arriving is the decision moment — take VoiceOver there.
            .onChange(of: inbox.state.phase) { _, phase in
                if phase == .comparing { primaryFocused = true }
            }
        }
    }
}

/// A plain accent-filled primary for hosts with no door geometry of their own
/// (the inline approver banners): white on the accent colour, which holds
/// contrast in light and dark.
public struct ApprovalPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .foregroundStyle(Color.white)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity((configuration.isPressed ? 0.75 : 1) * (enabled ? 1 : 0.55))
            .contentShape(Rectangle())
    }
}

/// The 6-digit code, grouped "123 456" for comparing by eye and read digit by
/// digit to VoiceOver. Scales with Dynamic Type; shrinks rather than wraps.
struct ApprovalCodeText: View {
    let code: String

    var body: some View {
        Text(HomeApproval.formatted(code))
            .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .textSelection(.disabled)
            .accessibilityLabel(HomeApprovalCopy.spoken(code))
    }
}
