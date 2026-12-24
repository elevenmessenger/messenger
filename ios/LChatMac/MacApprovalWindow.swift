import AppKit
import Combine
import LChatCore
import SwiftUI

// 🤖 The approval screen on the Mac: a small window of its own (mockup 12,
// signed off 2026-12-22). A request arrives in the middle of something else,
// so the window comes up beside it and takes nothing:
//
// - it never takes the keyboard by arriving, or by a click in it;
// - Return never allows. Space allows only once the person has pressed Tab in
//   this window, so typing meant for a chat can't approve a device;
// - Allow doesn't count until the code has been up for a moment
//   (ApprovalInbox.approve), so a click already on its way can't either;
// - closing it isn't an answer: the dot stays on the account menu, and
//   "Approve a new device…" brings back the same code.
//
// One window however many spaces are open, and with none open at all. It
// can sit beside a browser on this Mac, which may be the device that's asking.
@MainActor
final class MacApprovalWindow: NSObject, NSWindowDelegate {
    static let shared = MacApprovalWindow()
    static let size = NSSize(width: 340, height: 400)

    private(set) var panel: ApprovalPanel?
    private var inbox: ApprovalInbox?
    private var watching: Set<AnyCancellable> = []
    /// A request that came while Eleven was behind: the notification said so,
    /// and the window waits for the person to come back.
    private var waitingForUs = false

    /// Follow `inbox.showing` for as long as the app runs.
    func watch(_ inbox: ApprovalInbox) {
        self.inbox = inbox
        inbox.$showing.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, let inbox = self.inbox else { return }
            if inbox.showing { self.show(keyboard: false) } else { self.panel?.orderOut(nil) }
        }.store(in: &watching)
        // The window hasn't got the keyboard, so VoiceOver would never hear it.
        inbox.$state.map(HomeApprovalCopy.announcement).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] text in
            guard self?.inbox?.showing == true else { return }
            Self.say(text)
        }.store(in: &watching)
    }

    /// Asked for, from the account menu or the notification: the same window,
    /// with the keyboard in it. Nothing is selected until Tab.
    func open() {
        waitingForUs = false
        inbox?.showing = true
        show(keyboard: true)
    }

    func cameWhileAway() { waitingForUs = true }

    func cameBack() {
        guard waitingForUs, let inbox else { return }
        waitingForUs = false
        if inbox.hasRequest { inbox.showing = true }
    }

    private func show(keyboard: Bool) {
        guard let inbox else { return }
        let panel = panel ?? make(inbox)
        self.panel = panel
        if !panel.isVisible {
            panel.tabbed = false
            let main = NSApp.windows.first { $0 !== panel && $0.isVisible && $0.isMainWindow }
            let screen = main?.screen ?? NSScreen.main
            panel.setFrameOrigin(Self.place(Self.size, beside: main?.frame, on: screen?.visibleFrame ?? .zero, pointer: NSEvent.mouseLocation))
            panel.animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .utilityWindow
            Self.say(HomeApprovalCopy.announcement(inbox.state))
        }
        if keyboard { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
    }

    private func make(_ inbox: ApprovalInbox) -> ApprovalPanel {
        let panel = ApprovalPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                  styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.title = HomeApprovalCopy.windowTitle
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isExcludedFromWindowsMenu = false
        panel.level = .normal
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .participatesInCycle]
        panel.delegate = self
        let content = FirstClickView(rootView: MacApprovalContent(inbox: inbox, keys: panel.keys, close: { [weak panel] in panel?.close() }))
        content.safeAreaRegions = [] // the title bar is clear; the layout already leaves its height
        panel.contentView = content
        return panel
    }

    // The red button, ⌘W, Esc and the screen's own Close all end here.
    func windowWillClose(_ notification: Notification) { inbox?.close() }
    func windowDidResignKey(_ notification: Notification) { panel?.tabbed = false }

    private static func say(_ text: String) {
        guard !text.isEmpty else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Over the main window, clear of its message box and of the pointer: the
    /// first corner that is both. With no main window, the screen's corners.
    static func place(_ size: NSSize, beside main: NSRect?, on screen: NSRect, pointer: NSPoint) -> NSPoint {
        let area = (main?.intersection(screen)).flatMap { $0.width >= size.width && $0.height >= size.height ? $0 : nil } ?? screen
        let gap: CGFloat = 24, bar: CGFloat = main == nil ? 0 : 52, composer: CGFloat = main == nil ? 0 : 120
        let left = area.minX + gap, right = area.maxX - gap - size.width
        let top = area.maxY - gap - bar - size.height
        let bottom = min(area.minY + max(composer, gap), top)
        let spots = [NSPoint(x: right, y: top), NSPoint(x: left, y: top), NSPoint(x: right, y: bottom), NSPoint(x: left, y: bottom)]
            .map { NSPoint(x: min(max($0.x, screen.minX), screen.maxX - size.width), y: min(max($0.y, screen.minY), screen.maxY - size.height)) }
        return spots.first { !NSRect(origin: $0, size: size).insetBy(dx: -gap, dy: -gap).contains(pointer) } ?? spots[0]
    }
}

/// Holds the keyboard rules, so they stand whatever the screen inside does.
final class ApprovalPanel: NSPanel {
    final class Keys: ObservableObject { @Published var on = false }
    /// On once the person pressed Tab here: they mean to use the keyboard.
    let keys = Keys()
    var tabbed: Bool {
        get { keys.on }
        set { if keys.on != newValue { keys.on = newValue } }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
            switch event.keyCode {
            case 48 where !tabbed:                    // the first Tab
                tabbed = true                         // …the screen selects its top button
                return
            case 36, 76: return                       // Return, Enter
            case 49 where !tabbed: return             // Space
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

/// A click works at once, without first bringing the window forward.
private final class FirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

struct MacApprovalContent: View {
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var keys: ApprovalPanel.Keys
    let close: () -> Void

    var body: some View {
        ApprovalScreen(inbox: inbox, primaryStyle: MacDoorButtonStyle(prominent: true),
                       secondaryStyle: MacDoorButtonStyle(prominent: false), fixed: true,
                       keyboard: keys.on, onClose: close)
            .padding(EdgeInsets(top: 34, leading: 24, bottom: 20, trailing: 24))
            .frame(width: MacApprovalWindow.size.width, height: MacApprovalWindow.size.height)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}
