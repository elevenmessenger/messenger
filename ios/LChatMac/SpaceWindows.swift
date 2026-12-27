import AppKit
import Combine
import LChatCore
import SwiftUI

// Account data is shared; navigation, composers, palettes and viewers belong
// to each window's MacAppState. Sharing the backing arrays also prevents a
// secondary window from persisting a stale copy of the saved identities.
final class SharedSpaceState: ObservableObject {
    @Published var chats = MacChatsStore.load()
    @Published var instances = InstancesStore.load()
    @Published var recent = MacChatsStore.loadRecent()
    @Published var names: [String: String] = [:]
    @Published var avatars: [String: NSImage] = [:]
}

@MainActor
final class SpaceWindows {
    static let shared = SpaceWindows()
    private let states = NSMapTable<NSWindow, MacAppState>.weakToWeakObjects()
    private var windows: [SavedChat.ID: SpaceWindowController] = [:]

    var activeState: MacAppState? { state(for: NSApp.keyWindow) ?? state(for: NSApp.mainWindow) }

    func state(for window: NSWindow?) -> MacAppState? {
        guard let window else { return nil }
        return states.object(forKey: window)
    }

    func window(of app: MacAppState) -> NSWindow? {
        (states.keyEnumerator().allObjects as? [NSWindow])?.first { states.object(forKey: $0) === app }
    }

    func register(_ app: MacAppState, in window: NSWindow) {
        states.setObject(app, forKey: window)
    }

    func open(_ chat: SavedChat, sharing source: MacAppState, updates: GentleUpdateReminder) {
        if let existing = windows[chat.id] {
            existing.app?.selection = chat.id
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let app = MacAppState(sharing: source, selection: chat.id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = source.pickerLabel(chat)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 820, height: 560)
        window.contentView = NSHostingView(rootView: WindowViewport {
            RootView().environmentObject(app).environmentObject(updates)
        })
        let controller = SpaceWindowController(window: window, app: app)
        controller.onClose = { [weak self] in self?.windows.removeValue(forKey: chat.id) }
        windows[chat.id] = controller
        register(app, in: window)
        window.center()
        if let current = NSApp.keyWindow { window.cascadeTopLeft(from: NSPoint(x: current.frame.minX + 24, y: current.frame.maxY - 24)) }
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class SpaceWindowController: NSWindowController, NSWindowDelegate {
    private(set) var app: MacAppState?
    var onClose: (() -> Void)?

    init(window: NSWindow, app: MacAppState) {
        self.app = app
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func windowWillClose(_ notification: Notification) {
        // Release this window's panes and space-list sockets; the bounded shared
        // feed cache continues to manage cached message models. The sockets
        // live on the window's MacSpaceLives, not the panes, so stop them here.
        app?.spaceLives.stopAll()
        window?.contentView = nil
        window?.windowController = nil
        window?.delegate = nil
        app = nil
        onClose?()
    }
}

struct SpaceWindowRegistration: NSViewRepresentable {
    let app: MacAppState
    func makeNSView(context: Context) -> Anchor { Anchor(app: app) }
    func updateNSView(_ view: Anchor, context: Context) { view.app = app; view.register() }

    final class Anchor: NSView {
        var app: MacAppState
        init(app: MacAppState) { self.app = app; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); register() }
        func register() { if let window { SpaceWindows.shared.register(app, in: window) } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
