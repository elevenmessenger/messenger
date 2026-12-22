import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 🤖 The way on when no other device is in reach (mockup 08), one copy for iOS
// and the Mac: the link under the unlock doors, the screen it opens, Start
// fresh, and the two cards that go with them. StartFresh.swift decides what is
// offered; the words are LockoutCopy, the web's own.

/// Under the unlock doors, always: "I don't have another device". While a
/// request waits it also says, after a minute, why nothing may be happening.
public struct NoOtherDeviceLink: View {
    @ObservedObject var requester: ApprovalRequester
    let open: () -> Void
    @State private var hint = false

    public init(requester: ApprovalRequester, open: @escaping () -> Void) {
        self.requester = requester
        self.open = open
    }

    private var waiting: Bool { requester.state.phase == .waiting }

    public var body: some View {
        // Not while the codes are on screen: that's the moment to compare.
        if waiting || !requester.state.isLive {
            VStack(spacing: 6) {
                if hint && waiting { LockoutLine("out.hint", font: .footnote) }
                Button(LockoutCopy.t("out.link"), action: open)
                    .buttonStyle(.borderless)
                    .font(.subheadline.weight(.medium))
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
            }
            .task(id: waiting) {
                hint = false
                guard waiting, (try? await Task.sleep(for: .seconds(60))) != nil else { return }
                hint = true
                AccessibilityNotification.Announcement(LockoutCopy.t("out.hint")).post()
            }
        }
    }
}

/// "No other device to hand?", then "Start fresh?", then the phrase card. The
/// host shows it in a sheet that goes away with the lock.
public struct LockedOutView<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    let doors: PhraseConfirmDoors
    let requester: ApprovalRequester
    let instances: () -> [SavedInstance]
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    let usePasskey: () -> Void
    let usePhrase: () -> Void

    @State private var ways = LockedOut.Ways()
    @State private var code = ""
    @State private var looking = true
    @State private var copied = false
    @State private var confirming = false
    @State private var making = false
    @AccessibilityFocusState private var titleFocused: Bool

    public init(doors: PhraseConfirmDoors, requester: ApprovalRequester, instances: @escaping () -> [SavedInstance],
                primaryStyle: Primary, secondaryStyle: Secondary,
                usePasskey: @escaping () -> Void, usePhrase: @escaping () -> Void) {
        self.doors = doors
        self.requester = requester
        self.instances = instances
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
        self.usePasskey = usePasskey
        self.usePhrase = usePhrase
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if confirming { confirm } else { out }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .frame(maxWidth: .infinity)
        .onChange(of: confirming) { _, _ in titleFocused = true }
        .task {
            let seen = await LockedOut.look()
            (ways, code, looking) = (seen.ways, seen.code, false)
        }
        .sheet(isPresented: $making) {
            PhraseMakeSheet(mode: .fresh(instances()), doors: doors) { _ in making = false }
        }
    }

    // ---- the ways left ---------------------------------------------------------

    @ViewBuilder private var out: some View {
        title("out.title")
        line("out.sub")
        VStack(spacing: 8) {
            if ways.passkey { row("out.key", "key.fill", action: usePasskey) }
            if ways.phrase { row("out.phrase", "character.textbox", action: usePhrase) }
            ShareLink(item: LockoutCopy.t("invite.text")) { rowLabel("out.invite", "person.badge.plus") }
                .buttonStyle(.plain)
            if ways.fresh { row("out.fresh", "arrow.counterclockwise") { confirming = true } }
            if looking { ProgressView().controlSize(.small).padding(.vertical, 8) }
        }
        if ways.lost {
            Button(LockoutCopy.t("out.lost")) { confirming = true }
                .buttonStyle(.borderless)
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
        }
        line("out.note", font: .footnote)
        if !code.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(LockoutCopy.t("out.stuck")).font(.callout.weight(.semibold))
                line("out.stuck.sub", font: .footnote)
                Button(LockoutCopy.t(copied ? "out.copied" : "out.copy"), action: copyCode)
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func row(_ id: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(id, icon) }.buttonStyle(.plain)
    }

    private func rowLabel(_ id: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(LockoutCopy.t(id)).font(.body.weight(.semibold))
                Text(LockoutCopy.t(id + ".sub")).font(.footnote).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(12)
        .frame(minHeight: 52)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }

    private func copyCode() {
        #if canImport(UIKit)
        UIPasteboard.general.string = code
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #endif
        copied = true
        AccessibilityNotification.Announcement(LockoutCopy.t("out.copied")).post()
    }

    // ---- Start fresh? ------------------------------------------------------------

    @ViewBuilder private var confirm: some View {
        title("fresh.title")
        line("fresh.sub")
        VStack(alignment: .leading, spacing: 10) {
            ForEach(1..<4) { n in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(n, format: .number).font(.callout.weight(.semibold)).monospacedDigit()
                    Text(LockoutCopy.t("fresh.\(n)")).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        if ways.lost { warning("fresh.lost") }
        warning("fresh.note")
        VStack(spacing: 10) {
            Button(LockoutCopy.t("fresh.go")) {
                requester.cancel() // an answer now would hand over the key to the OLD list
                making = true
            }
            .buttonStyle(primaryStyle)
            Button(LockoutCopy.t("fresh.no")) { confirming = false }.buttonStyle(secondaryStyle)
        }
        .padding(.top, 6)
    }

    private func warning(_ id: String) -> some View {
        Label {
            Text(LockoutCopy.t(id)).font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private func title(_ id: String) -> some View {
        Text(LockoutCopy.t(id))
            .font(.title2.weight(.bold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
    }

    private func line(_ id: String, font: Font = .callout) -> some View {
        Text(LockoutCopy.t(id)).font(font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A centred secondary line in the unlock doors' register.
public struct LockoutLine: View {
    let text: String
    let font: Font
    public init(_ id: String, _ vars: [String: String] = [:], font: Font = .callout) {
        text = LockoutCopy.t(id, vars)
        self.font = font
    }
    public var body: some View {
        Text(text).font(font).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// After starting fresh, an empty list says what to do next.
public struct RejoinSpacesCard: View {
    public init() {}
    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(LockoutCopy.t("fresh.done"))
                } icon: { // colour on the icon only (contrast)
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                }
                .font(.headline)
                Text(LockoutCopy.t("fresh.done.sub")).font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(LockoutCopy.t("fresh.rejoin")).font(.headline)
                Text(LockoutCopy.t("fresh.rejoin.sub")).font(.callout).foregroundStyle(.secondary)
            }
            ShareLink(LockoutCopy.t("fresh.ask"), item: LockoutCopy.t("invite.text"))
                .buttonStyle(.bordered)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 420, alignment: .leading)
    }
}

/// "This iPhone can't approve your other devices yet": it holds spaces, but
/// nobody signed in to an Eleven account here, so a new device asking to be let
/// in would wait forever. "Not now" puts it away for good on this device; the
/// account menu still has Sign in.
public struct ApproverCard: View {
    let deviceNoun: String
    let signIn: () -> Void
    @AppStorage(LockedOut.approverSnoozeKey) private var snoozed = false

    public init(deviceNoun: String = HomeDeviceKey.deviceNoun, signIn: @escaping () -> Void) {
        self.deviceNoun = deviceNoun
        self.signIn = signIn
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LockoutCopy.t("approver.title", ["device": deviceNoun])).font(.callout.weight(.semibold))
            Text(LockoutCopy.t("approver.sub")).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button(LockoutCopy.t("approver.go"), action: signIn).fontWeight(.semibold)
                Button(LockoutCopy.t("approver.later")) { snoozed = true }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }
}
