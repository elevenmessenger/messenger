import LChatCore
import Sparkle
import SwiftUI

// 🤖 The Settings window: the app's own settings and, under them, the spaces
// this person runs. Each of those is that space's Admin (MacAdminSpace.swift).
// People who don't run a space never see the second list.
enum MacSettingsPane: Hashable {
    case general, updates, advanced
    case space(String) // SavedInstance.id
}

// 🤖 Where Settings is, so anything in the app can open it at a page: a space's
// menu, New chat's Admin row, /themes, the sign-in steps.
@MainActor
final class MacSettingsRoute: ObservableObject {
    static let shared = MacSettingsRoute()
    @Published private(set) var pane = MacSettingsPane.general
    @Published var path: [AdminPlace] = []
    /// SwiftUI keeps a closed Settings window's views, so its page is only drawn,
    /// and only reads anything, while it's open.
    @Published fileprivate(set) var isOpen = true
    fileprivate(set) weak var window: NSWindow?
    /// The app's own way to open the window. A window we make ourselves
    /// (SpaceWindows) can't, so the main one leaves it here.
    var open: () -> Void = {}

    /// Chosen in the list: that page, from its start.
    func choose(_ next: MacSettingsPane) {
        path = []
        pane = next
    }

    func show(_ next: MacSettingsPane, at place: AdminPlace? = nil) {
        choose(next)
        if let place, place != .home { path = [place] }
        NSApp.activate(ignoringOtherApps: true)
        open()
    }

    /// The button on a line in Admin's chat.
    func press(_ url: URL, in space: SavedInstance?) -> OpenURLAction.Result {
        guard let place = AdminChatLine.place(from: url), let space else { return .systemAction }
        show(.space(space.id), at: place)
        return .handled
    }
}

struct MacSettingsOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings
    func body(content: Content) -> some View {
        content.onAppear { MacSettingsRoute.shared.open = { openSettings() } }
    }
}

/// SwiftUI makes a Settings window that can't be resized and centres its title
/// over its buttons, whatever the scene says, and puts both back as it goes.
private struct WindowShape: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var mask: NSKeyValueObservation?
        private var comings: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            comings.forEach(NotificationCenter.default.removeObserver)
            comings = window.map { window in
                MacSettingsRoute.shared.window = window
                return [(NSWindow.didBecomeKeyNotification, true), (NSWindow.didChangeOcclusionStateNotification, true), (NSWindow.willCloseNotification, false)].map { name, on in
                    NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak window] _ in
                        // In the Dock or hidden it's still open, and keeps its page.
                        MainActor.assumeIsolated { if !on || window?.isVisible == true { MacSettingsRoute.shared.isOpen = on } }
                    }
                }
            } ?? []
            mask = window?.observe(\.styleMask, options: .initial) { window, _ in
                // Once whatever is changing it has finished.
                DispatchQueue.main.async { [weak window] in window.map(Self.shape) }
            }
        }
        private static func shape(_ window: NSWindow) {
            if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
            if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct MacSettingsWindow: View {
    let updater: SPUUpdater
    @EnvironmentObject var app: MacAppState
    @ObservedObject var route = MacSettingsRoute.shared
    @ObservedObject var spaces = AdminSpaces.shared

    static let spacesTitle = "Spaces you run"

    /// Only those in the rail: one that isn't has no store kept for it
    /// (RootView's `retain(only:)`), and can't be opened here anyway.
    private var railed: [SavedInstance] {
        let rail = Set(app.chats.compactMap { $0.origin?.absoluteString })
        return app.instancesInRailOrder().filter { rail.contains($0.origin) }
    }
    private var mine: [SavedInstance] { railed.filter { spaces.runs($0.id) } }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { route.pane }, set: { if let next = $0, next != route.pane { route.choose(next) } })) {
                Label("General", systemImage: "gearshape").tag(MacSettingsPane.general)
                Label("Updates", systemImage: "arrow.down.circle").tag(MacSettingsPane.updates)
                Label("Advanced", systemImage: "wrench.and.screwdriver").tag(MacSettingsPane.advanced)
                if !mine.isEmpty {
                    Section(Self.spacesTitle) {
                        ForEach(mine) { inst in
                            Label { Text(app.pickerLabel(for: inst)).lineLimit(1) } icon: { icon(inst) }
                                .badge(spaces.waiting[inst.id] ?? 0)
                                .tag(MacSettingsPane.space(inst.id))
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            if route.isOpen { detail }
        }
        // One size for every page, and theirs to change: a grouped form scrolls.
        .frame(minWidth: 760, idealWidth: 860, minHeight: 480, idealHeight: 620)
        .background(WindowShape())
        .task(id: Set(route.isOpen ? railed.map(\.id) : [])) { look() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { if $0.object as? NSWindow === route.window { look() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in look() }
    }

    @ViewBuilder private var detail: some View {
        switch route.pane {
        case .general: MacSettingsView().navigationTitle("General")
        case .updates: UpdatesSettingsView(updater: updater).navigationTitle("Updates")
        case .advanced: MacAdvancedSettingsView().navigationTitle("Advanced")
        case .space(let id):
            if let inst = railed.first(where: { $0.id == id }) {
                MacAdminSpace(instance: inst, store: app.spaceLives.live(for: inst).store).id(id)
            } else {
                // Signed out of, or removed, while it was showing.
                Color.clear.onAppear { route.choose(.general) }
            }
        }
    }

    private func look() {
        guard route.window?.isVisible == true else { return } // not closed, in the Dock or hidden
        Task { await spaces.look(at: railed) }
    }

    private func icon(_ inst: SavedInstance) -> some View {
        let chat = app.chats.first { $0.origin?.absoluteString == inst.origin }
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return Group {
            if let image = chat.flatMap({ app.avatars[$0.id] }) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(chat.flatMap { app.initials()[$0.id] } ?? "").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(hue: app.hue(for: chat?.id ?? inst.id), saturation: 0.55, brightness: 0.6))
            }
        }
        .frame(width: 20, height: 20)
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}
