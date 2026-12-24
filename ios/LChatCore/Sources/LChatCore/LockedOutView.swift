import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 🤖 Everything a locked screen doesn't lead with (mockups 08 and 11), one copy
// for iOS and the Mac: the "Other ways in" sheet, Start fresh, and the two
// cards that go with them. LockedScreen.swift decides what is offered; the
// words are LockoutCopy, the web's own.

/// "Other ways in": the one sheet behind the quiet link on every locked screen,
/// then "Start fresh?", then the phrase card. It lists only what this account
/// has. UnlockScreen presents it and runs the picked way once it has gone.
public struct LockedOutView<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    let ways: OtherWays
    let look: LockedOut.Look
    let doors: PhraseConfirmDoors
    let requester: ApprovalRequester
    let instances: () -> [SavedInstance]
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    /// nil hides the two rows a host can't offer (a sheet over spaces that are
    /// already here has its own ways to add one, and nowhere to sign out to).
    let addFromLink: (() -> Void)?
    let switchAccount: (() -> Void)?
    let pick: (LockedScreen.Main) -> Void
    @Binding var confirming: Bool

    @State private var copied = false
    @State private var making = false
    @AccessibilityFocusState private var titleFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if confirming { confirm } else { out }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .frame(maxWidth: .infinity)
        .onChange(of: confirming) { _, _ in titleFocused = true }
        .sheet(isPresented: $making) {
            PhraseMakeSheet(mode: .fresh(instances()), doors: doors) { _ in making = false }
        }
    }

    // ---- the ways left ---------------------------------------------------------

    @ViewBuilder private var out: some View {
        if !ways.note.isEmpty {
            Text(ways.note).font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
        }
        if ways.opens {
            group("ways.unlock") {
                if ways.phrase { row("out.phrase", "character.textbox") { pick(.phrase) } }
                if ways.passkey {
                    row("out.key", "key.fill", sub: look.ways.tried ? "out.key.tried" : "out.key.sub") { pick(.passkey) }
                }
                if ways.device {
                    Button { pick(.device) } label: {
                        rowLabel(HomeApprovalCopy.startButton, icon: "laptopcomputer.and.iphone")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        group("ways.cant") {
            ShareLink(item: LockoutCopy.t("invite.text")) {
                rowLabel(LockoutCopy.t("out.invite"), LockoutCopy.t("out.invite.sub"), icon: "person.badge.plus")
            }
            .buttonStyle(.plain)
            if let addFromLink {
                Button(action: addFromLink) {
                    rowLabel(AddFromLinkCopy.addFromLinkTitle, AddFromLinkCopy.fieldPrompt, icon: "link")
                }
                .buttonStyle(.plain)
            }
            if ways.fresh { row("out.fresh", "arrow.counterclockwise") { confirming = true } }
        }
        if let switchAccount {
            Button(action: switchAccount) {
                rowLabel(LockoutCopy.t("ways.account"), icon: "person.crop.circle")
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        if !look.code.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(LockoutCopy.t("out.stuck")).font(.callout.weight(.semibold))
                line("out.stuck.sub", font: .footnote)
                Button(LockoutCopy.t(copied ? "out.copied" : "out.copy"), action: copyCode)
                    .buttonStyle(.bordered)
                    #if os(iOS)
                    .controlSize(.large) // 44 pt or more
                    #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        }
    }

    private func group<Rows: View>(_ id: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LockoutCopy.t(id))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            rows()
        }
        .padding(.top, 4)
    }

    private func row(_ id: String, _ icon: String, sub: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(LockoutCopy.t(id), LockoutCopy.t(sub ?? id + ".sub"), icon: icon) }
            .buttonStyle(.plain)
    }

    private func rowLabel(_ title: String, _ sub: String = "", icon: String) -> some View {
        HStack(spacing: 12) {
            // The largest text needs the room, and would outgrow the icon's column.
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 26)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if !sub.isEmpty { Text(sub).font(.footnote).foregroundStyle(.quiet) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.quiet)
                .accessibilityHidden(true)
        }
        .padding(12)
        .frame(minHeight: 52)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }

    private func copyCode() {
        #if canImport(UIKit)
        UIPasteboard.general.string = look.code
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(look.code, forType: .string)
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
                    Text(LockoutCopy.t("fresh.\(n)", ["device": HomeDeviceKey.deviceNoun])).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        if look.ways.tried { warning("fresh.key") }
        if look.ways.lost { warning("fresh.lost") }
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
        Text(LockoutCopy.t(id)).font(font).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
    }
}

/// After starting fresh, an empty list says what to do next.
public struct RejoinSpacesCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize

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
                Text(LockoutCopy.t("fresh.done.sub")).font(.callout).foregroundStyle(.quiet)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(LockoutCopy.t("fresh.rejoin")).font(.headline)
                Text(LockoutCopy.t("fresh.rejoin.sub")).font(.callout).foregroundStyle(.quiet)
            }
            ShareLink(item: LockoutCopy.t("invite.text")) {
                Label(LockoutCopy.t("fresh.ask"), systemImage: "square.and.arrow.up")
                    #if os(iOS)
                    .foregroundStyle(ReadableColor.accentText)
                    #endif
            }
            .buttonStyle(.bordered)
            .tint(nil) // the plain grey button: a tint colours it, and the words read worse on that
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 420, alignment: .leading)
        .readableColors()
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
            Text(LockoutCopy.t("approver.sub")).font(.callout).foregroundStyle(.quiet)
            HStack(spacing: 20) {
                Button(LockoutCopy.t("approver.go"), action: signIn).fontWeight(.semibold)
                Button(LockoutCopy.t("approver.later")) { snoozed = true }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
        .readableColors()
    }
}
