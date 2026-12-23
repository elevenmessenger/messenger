import SwiftUI

// 🤖 The locked screen (mockup 11), one copy for iOS and the Mac: one message,
// one button, one quiet link, and the sheet behind it. LockedScreen decides
// what it says; this draws it and runs what's tapped. The host supplies the
// acts, since each app signs in and restores spaces its own way, and its own
// button styles, so the button matches the sign-in ones.

/// What an unlock screen needs from the app around it.
public struct UnlockHost {
    public var deviceNoun = HomeDeviceKey.deviceNoun
    /// nil while the account's ways in are being read.
    public var look: LockedOut.Look?
    /// A sign-in sheet is up, or its answer is being checked.
    public var busy = false
    /// The list is being opened.
    public var opening = false
    /// Said in place of the usual line: why the last unlock didn't work.
    public var status: String?
    public var doors: PhraseConfirmDoors
    public var instances: () -> [SavedInstance]
    /// Look again (SealedRecheck), then restore whatever that opened.
    public var recheck: () async -> Void
    /// Read the ways in again, after a read that failed.
    public var readWays: () -> Void
    public var askAnotherDevice: () -> Void
    public var usePasskey: () -> Void
    public var usePhrase: (String) async throws -> Void
    public var addFromLink: (() -> Void)?
    public var switchAccount: (() -> Void)?

    public init(look: LockedOut.Look?, doors: PhraseConfirmDoors, instances: @escaping () -> [SavedInstance],
                recheck: @escaping () async -> Void, readWays: @escaping () -> Void,
                askAnotherDevice: @escaping () -> Void, usePasskey: @escaping () -> Void,
                usePhrase: @escaping (String) async throws -> Void) {
        self.look = look
        self.doors = doors
        self.instances = instances
        self.recheck = recheck
        self.readWays = readWays
        self.askAnotherDevice = askAnotherDevice
        self.usePasskey = usePasskey
        self.usePhrase = usePhrase
    }
}

public struct UnlockScreen<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    let host: UnlockHost
    @ObservedObject var requester: ApprovalRequester
    @ObservedObject private var recheck = SealedRecheck.shared
    /// The app's mark over the message; nil where the surroundings already say
    /// whose screen this is.
    let mark: Image?
    /// Off under a bar that already carries the heading.
    let showsTitle: Bool
    /// Message in the middle, button at the bottom: a screen of its own.
    let fills: Bool
    let primaryStyle: Primary
    let secondaryStyle: Secondary

    @State private var hinted = false
    @State private var phraseOpen = false
    @State private var othersOpen = false
    @State private var confirmingFresh = false
    /// The way picked in the sheet, run once it has gone: two sheets can't be
    /// up at once.
    @State private var picked: (() -> Void)?
    @AccessibilityFocusState private var focus: Focus?
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Focus { case title, line, code }

    public init(host: UnlockHost, requester: ApprovalRequester, mark: Image? = nil, showsTitle: Bool = true,
                fills: Bool = false, primaryStyle: Primary, secondaryStyle: Secondary) {
        self.host = host
        self.requester = requester
        self.mark = mark
        self.showsTitle = showsTitle
        self.fills = fills
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
    }

    private var screen: LockedScreen {
        var f = LockedScreen.Facts()
        f.recheck = recheck.state
        f.request = requester.state
        f.busyNote = requester.busyNote
        f.stopped = requester.stopped
        f.hinted = hinted
        f.look = host.look
        f.opening = host.opening
        f.status = host.status
        f.newKeyElsewhere = LockedOut.newKeyElsewhere
        f.deviceNoun = host.deviceNoun
        return LockedScreen(f)
    }

    /// The largest text sizes need the room for the words.
    private var plain: Bool { typeSize.isAccessibilitySize }
    private var waiting: Bool { requester.state.phase == .waiting }

    public var body: some View {
        Group {
            // The phrase has the screen to itself; a request that got its code
            // takes it back.
            if phraseOpen && !requester.state.isLive { phrase } else { message(screen) }
        }
        .readableColors()
        .sheet(isPresented: $othersOpen, onDismiss: runPicked) { others.readableColors() }
        // Say "locked" only once that's known. Runs again if the answer is
        // dropped (another sign-in landed while looking).
        .task(id: recheck.state) {
            // Its own task: this one ends as soon as the state moves on.
            if recheck.state == .unknown { Task { await host.recheck() } }
            if recheck.state == .locked, let look = host.look, look.ways == LockedOut.Ways() { host.readWays() }
        }
        .task(id: waiting) {
            hinted = false
            guard waiting, (try? await Task.sleep(for: .seconds(60))) != nil else { return }
            hinted = true
            AccessibilityNotification.Announcement(LockoutCopy.t("out.hint")).post()
        }
        .onChange(of: requester.state.phase) { _, phase in
            // The code is here: that's what to look at, whatever is open.
            if phase == .comparing, !confirmingFresh { othersOpen = false }
            focus = phase == .comparing ? .code : (screen.title.isEmpty ? .line : .title)
        }
    }

    // ---- one message, one button, one link -----------------------------------------

    private func message(_ s: LockedScreen) -> some View {
        VStack(spacing: 0) {
            if fills { Spacer(minLength: 12) }
            VStack(spacing: 14) {
                if let mark, !plain, !requester.state.isLive {
                    mark.resizable()
                        .frame(width: 76, height: 76)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .accessibilityHidden(true)
                }
                if !s.title.isEmpty, showsTitle || !s.titleRepeats, !(plain && s.titleRepeats) {
                    Text(s.title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($focus, equals: .title)
                }
                if !s.line.isEmpty {
                    Text(s.line)
                        // With no heading the line is the message, so it reads as one.
                        .font(s.title.isEmpty ? .body : .callout)
                        .foregroundStyle(s.title.isEmpty ? Color.primary : ReadableColor.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityFocused($focus, equals: .line)
                }
                if !s.code.isEmpty {
                    ApprovalCodeText(code: s.code)
                        .padding(.vertical, 6)
                        .accessibilityFocused($focus, equals: .code)
                }
                if s.waiting { ProgressView().padding(.top, 2) }
            }
            if fills { Spacer(minLength: 24) }
            VStack(spacing: 6) {
                if let main = s.main {
                    button(main)
                        #if os(macOS)
                        .frame(maxWidth: 280)
                        #endif
                }
                if let link = s.link {
                    quiet(LockedScreen.words(link)) { follow(link) }.disabled(host.busy)
                }
            }
            .padding(.top, fills ? 0 : 18)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
    }

    private func button(_ main: LockedScreen.Main) -> some View {
        let spinning = main == .passkey ? host.busy : (requester.starting && (main == .device || main == .askAgain))
        return Button { act(main) } label: {
            HStack(spacing: 8) {
                if spinning {
                    ProgressView().controlSize(.small).tint(.white)
                } else if let icon = Self.icon(main), !plain {
                    Image(systemName: icon).accessibilityHidden(true)
                }
                Text(LockedScreen.words(main)).multilineTextAlignment(.center)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, plain ? 10 : 0)
        }
        .buttonStyle(primaryStyle)
        .disabled(host.busy || requester.starting)
    }

    /// A link's height goes inside its label: a frame around the button makes
    /// room for a finger without taking the tap.
    private func quiet(_ words: String, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(words)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(host.busy ? .secondary : ReadableColor.accentText)
                .multilineTextAlignment(.center)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 28)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    private static func icon(_ main: LockedScreen.Main) -> String? {
        switch main {
        case .passkey: return "person.badge.key.fill"
        case .device: return "laptopcomputer.and.iphone"
        case .phrase: return "character.textbox"
        case .retry, .askAgain, .codesMatch: return nil
        }
    }

    // ---- what they do ----------------------------------------------------------------

    private func act(_ main: LockedScreen.Main) {
        switch main {
        case .retry: Task { await host.recheck() }
        case .device, .askAgain: host.askAnotherDevice()
        case .codesMatch: requester.confirmCodesMatch()
        case .passkey, .phrase:
            // Any other way ends a request that's open, and clears what the
            // last one said.
            if requester.state.isLive { requester.cancel() }
            requester.reset()
            if main == .passkey { host.usePasskey() } else { phraseOpen = true }
        }
    }

    private func follow(_ link: LockedScreen.Link) {
        if link == .codesDontMatch { requester.codesDontMatch() } else {
            confirmingFresh = false
            othersOpen = true
        }
    }

    private func pick(_ way: @escaping () -> Void) {
        picked = way
        othersOpen = false
    }

    private func runPicked() {
        confirmingFresh = false
        picked?()
        picked = nil
    }

    // ---- the phrase --------------------------------------------------------------------

    private var phrase: some View {
        VStack(spacing: 8) {
            if fills { Spacer(minLength: 12) }
            PhraseEntryView(onSubmit: host.usePhrase)
            quiet(PhraseCopy.t("sealed.cancel")) { phraseOpen = false }
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
            if fills { Spacer(minLength: 24) }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
    }

    // ---- everything else ----------------------------------------------------------------

    private var others: some View {
        let look = host.look ?? LockedOut.Look()
        let view = LockedOutView(
            ways: OtherWays(look, lead: screen.main ?? .device), look: look, doors: host.doors, requester: requester,
            instances: host.instances, primaryStyle: primaryStyle, secondaryStyle: secondaryStyle,
            addFromLink: host.addFromLink.map { go in { pick(go) } },
            switchAccount: host.switchAccount.map { go in { pick { requester.cancel(); go() } } },
            pick: { way in pick { act(way) } }, confirming: $confirmingFresh)
        #if os(iOS)
        return NavigationStack {
            ScrollView { view.padding(20) }
                .navigationTitle(confirmingFresh ? "" : LockoutCopy.t("ways.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { othersOpen = false } }
                }
        }
        #else
        return VStack(alignment: .leading, spacing: 14) {
            if !confirmingFresh {
                Text(LockoutCopy.t("ways.title")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            view
            HStack {
                Spacer()
                Button("Close") { othersOpen = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(28)
        .frame(width: 460)
        #endif
    }
}
