import LChatCore
import SwiftUI

// Native layout: a fixed server rail on the left, the selected instance's web feed
// on the right. A plain HStack (not NavigationSplitView) keeps the rail always
// visible — no collapse / "Hide Sidebar" toggle. The title bar is hidden
// (LChatMacApp); the top of the rail is draggable via the system title-bar region,
// and the web header is made draggable by an injected script (see ChatFeedWebView).
struct RootView: View {
    @EnvironmentObject var app: MacAppState

    // Chats whose webview has been created. Once opened, a webview stays mounted
    // (just hidden) so switching back is instant — no reload / loader.
    @State private var activated: Set<SavedChat.ID> = []
    // Servers ▸ Native Feed (Debug): show the natively-decrypted feed beside the
    // webview to diff the two pipelines (docs/native-chat.md commit 4).
    @AppStorage("nativeFeedDebug") private var nativeFeedDebug = false
    // View ▸ Use Web App: fall back to the full web client — still the only
    // home for mini-apps, admin, profile editing and joining. Off = the native
    // takeover surface for any instance with a native identity.
    @AppStorage("useWebApp") private var useWebApp = false

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 76)
            Divider()
            detail
            if nativeFeedDebug {
                Divider()
                nativeDebugPane
            }
        }
        .ignoresSafeArea()
        .coordinateSpace(.named(RailTooltip.space))
        // The rail is narrow and clips, so the hover label is drawn here, over the
        // whole window, positioned to the right of the hovered icon.
        .overlayPreferenceValue(RailTooltipKey.self) { info in
            Group {
                if let info {
                    RailTooltipLabel(text: info.text)
                        .offset(x: 64, y: info.y - 13)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
        }
        .sheet(isPresented: $app.showAdd) { AddChatView() }
        // ⌘K quick-switch palette, drawn over the whole window (above the web feed).
        .overlay { if app.showPalette { CommandPalette() } }
        // The photo / video lightboxes, zooming out of their bubble over black.
        .overlay {
            if let item = app.lightbox {
                LightboxOverlay(item: item) { app.lightbox = nil }
            }
        }
        .overlay {
            if let item = app.videoLightbox {
                VideoLightboxOverlay(item: item) { app.videoLightbox = nil }
            }
        }
        .overlay {
            if let item = app.youtubeLightbox {
                YouTubeLightboxOverlay(item: item) { app.youtubeLightbox = nil }
            }
        }
    }

    // The native-feed debug pane for the selected server — needs its extracted
    // identity (ChatFeedWebView parks one the first time a feed loads).
    @ViewBuilder private var nativeDebugPane: some View {
        if let inst = selectedInstance {
            NativeFeedDebugPane(instance: inst)
                .id(inst.id) // switching servers rebuilds the pane's store
        } else {
            Text("No native identity for this server yet —\nits feed stores one when it loads.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(width: 480)
                .frame(maxHeight: .infinity)
        }
    }

    private var selectedInstance: SavedInstance? {
        guard let origin = app.selected?.origin?.absoluteString else { return nil }
        return app.instances.first { $0.origin == origin }
    }

    private func nativeInstance(for chat: SavedChat) -> SavedInstance? {
        guard let origin = chat.origin?.absoluteString else { return nil }
        return app.instances.first { $0.origin == origin }
    }

    // Every opened instance stays alive in the ZStack; only the selected one is
    // visible and interactive. A newly-selected instance is added to `activated`,
    // so its webview is created once and then cached (its WebSocket stays live in
    // the background, so switching back shows an up-to-date feed immediately).
    private var detail: some View {
        ZStack {
            ForEach(app.chats) { chat in
                if activated.contains(chat.id) {
                    Group {
                        // The takeover: native chat is the main surface once an
                        // instance holds its native identity; the webview runs
                        // it otherwise (which is also how a fresh join gets its
                        // identity extracted in the first place).
                        if !useWebApp, let inst = nativeInstance(for: chat) {
                            NativeChatView(instance: inst)
                                .id(inst.id)
                        } else {
                            ChatFeedWebView(chat: chat, app: app, isActive: chat.id == app.selection)
                        }
                    }
                    .opacity(chat.id == app.selection ? 1 : 0)
                    .allowsHitTesting(chat.id == app.selection)
                }
            }
            if app.selected == nil {
                ContentUnavailableView(
                    "No chat selected",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Add a chat with the + button.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if let s = app.selection { activated.insert(s) } }
        .onChange(of: app.selection) { _, s in if let s { activated.insert(s) } }
    }
}

// Discord-style rail tooltip: appears instantly on hover, in a fixed position to
// the right of the hovered icon (unlike the native ~1s-delay tooltip near the
// cursor). Icons publish their name + vertical midpoint via a preference; RootView
// reads it and draws the label in an overlay so it isn't clipped by the rail.
enum RailTooltip { static let space = "rail" }

struct RailTooltipInfo: Equatable {
    var text: String
    var y: CGFloat
}

struct RailTooltipKey: PreferenceKey {
    static let defaultValue: RailTooltipInfo? = nil
    static func reduce(value: inout RailTooltipInfo?, nextValue: () -> RailTooltipInfo?) {
        value = value ?? nextValue()
    }
}

struct RailTooltipLabel: View {
    let text: String
    private let fill = Color(white: 0.14)

    var body: some View {
        HStack(spacing: 0) {
            LeftArrow()
                .fill(fill)
                .frame(width: 6, height: 11)
            Text(text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
        }
        .shadow(color: .black.opacity(0.28), radius: 6, y: 1)
        .fixedSize()
    }
}

// A small left-pointing triangle for the tooltip — apex toward the icon.
struct LeftArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// What the web layer offers the palette (window.lchatPaletteItems in shell.js):
// the current server's chats plus the actions available to this member right now.
private struct PaletteChat: Decodable, Identifiable {
    let id: String
    let name: String
    let glyph: String?   // set for an app-thread (To-do, …); nil = person/group
    let active: Bool
}

private struct PaletteAction: Decodable, Identifiable {
    let id: String
    let label: String
    var danger: Bool?
}

private struct PaletteWebItems: Decodable {
    var chats: [PaletteChat]
    var actions: [PaletteAction]
}

// One flat, keyboard-navigable list mixing all four row kinds.
private enum PaletteRow: Identifiable {
    case chat(PaletteChat)
    case server(SavedChat)
    case action(PaletteAction)
    case connect
    var id: String {
        switch self {
        case .chat(let c): return "chat:" + c.id
        case .server(let s): return "server:" + s.id
        case .action(let a): return "action:" + a.id
        case .connect: return "connect"
        }
    }
}

// ⌘K command palette: jump to any chat on the current server, run an action
// (new chat, invite someone, theme, …), or switch to another server. Servers are
// native state; the chats and actions come from the web layer over the
// lchatPaletteItems / lchatPaletteRun bridge (shell.js) — labels and behaviour
// keep one source of truth there, native only draws rows and posts the pick
// back. Drawn as an overlay (like the rail tooltip) so it sits above the
// WKWebView feed; type to filter, ↑/↓ to move, ↩ to open, esc to dismiss.
struct CommandPalette: View {
    @EnvironmentObject var app: MacAppState
    @State private var query = ""
    @State private var index = 0
    @State private var web = PaletteWebItems(chats: [], actions: [])
    @FocusState private var focused: Bool

    // Recency rank for a server (0 = most recently opened); unopened sort last.
    private func recencyRank(_ chat: SavedChat) -> Int {
        app.recent.firstIndex(of: chat.id) ?? Int.max
    }

    // Other servers, phrased as a switch ("Switch to Paul's team") — the one
    // you're on is represented by its chats above, so it isn't offered again.
    // With no query: most-recently-opened first, then any never-opened in saved
    // order. With a query: fuzzy subsequence match on the row label or host, best
    // score first, ties broken by recency — so "cfc" (or "switch") finds
    // "Switch to Campbell family chat", and among comparable matches the one
    // used most recently wins.
    private func serverMatches(_ q: String) -> [SavedChat] {
        let ranked = app.chats.filter { $0.id != app.selection }.enumerated().map {
            (chat: $0.element, order: $0.offset, recency: recencyRank($0.element))
        }
        if q.isEmpty {
            return ranked
                .sorted { $0.recency != $1.recency ? $0.recency < $1.recency : $0.order < $1.order }
                .map(\.chat)
        }
        return ranked
            .compactMap { r -> (chat: SavedChat, score: Int, order: Int, recency: Int)? in
                let scores = [fuzzyScore(q, "Switch to " + app.serverName(r.chat)),
                              fuzzyScore(q, r.chat.origin?.host ?? "")].compactMap { $0 }
                guard let best = scores.max() else { return nil }
                return (r.chat, best, r.order, r.recency)
            }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.recency != $1.recency { return $0.recency < $1.recency }
                return $0.order < $1.order
            }
            .map(\.chat)
    }

    // The full list, in section order: chats on this server (the web layer already
    // sorted them pinned-then-recent, capped when idle so servers and actions stay
    // in reach), other servers, actions, and "Connect to a new space…" pinned last.
    private var rows: [PaletteRow] {
        let q = query.filter { !$0.isWhitespace }
        var out: [PaletteRow] = []
        if q.isEmpty {
            out += web.chats.prefix(6).map { .chat($0) }
        } else {
            out += web.chats
                .compactMap { c in fuzzyScore(q, c.name).map { (chat: c, score: $0) } }
                .sorted { $0.score > $1.score }
                .map { .chat($0.chat) }
        }
        out += serverMatches(q).map { .server($0) }
        if q.isEmpty {
            out += web.actions.map { .action($0) }
        } else {
            out += web.actions
                .compactMap { a in fuzzyScore(q, a.label).map { (action: a, score: $0) } }
                .sorted { $0.score > $1.score }
                .map { .action($0.action) }
        }
        out.append(.connect)
        return out
    }

    // Query chars must appear in `text` in order (case-insensitive). Word-boundary
    // and contiguous matches score higher; nil when it isn't a subsequence at all.
    private func fuzzyScore(_ query: String, _ text: String) -> Int? {
        let q = Array(query.lowercased())
        let t = Array(text.lowercased())
        var qi = 0, score = 0, prevMatch = -2
        var prevChar: Character?
        for (ti, ch) in t.enumerated() {
            if qi < q.count, ch == q[qi] {
                if prevChar == nil || !(prevChar!.isLetter || prevChar!.isNumber) { score += 10 }
                if ti == prevMatch + 1 { score += 5 }
                score += 1
                prevMatch = ti
                qi += 1
            }
            prevChar = ch
        }
        return qi == q.count ? score : nil
    }

    var body: some View {
        let inits = app.initials()
        let rows = self.rows
        return ZStack(alignment: .top) {
            Color.black.opacity(0.2).ignoresSafeArea()
                .onTapGesture { close() }
            VStack(spacing: 0) {
                // Search field: leading magnifying glass + a big, quiet placeholder.
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Jump to…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 21))
                        .focused($focused)
                        .onSubmit(activate)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 17)
                Divider().opacity(0.5)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                                paletteRow(row, inits: inits, highlighted: i == index)
                                    .id(row.id)
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 340)
                    // Keep the keyboard highlight in view as ↑/↓ walk the list. An
                    // explicit directional anchor (not nil, which macOS sometimes
                    // ignores): moving down pins the row to the bottom edge, moving
                    // up to the top — the ScrollView clamps, so nothing moves until
                    // the highlight actually reaches an edge.
                    .onChange(of: index) { old, new in
                        if new < rows.count {
                            proxy.scrollTo(rows[new].id, anchor: new > old ? .bottom : .top)
                        }
                    }
                }
                Divider().opacity(0.5)
                // Footer hint bar, à la TinyStart's status line.
                HStack(spacing: 16) {
                    hint("↩", "Open")
                    hint("↑ ↓", "Navigate")
                    hint("esc", "Dismiss")
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
            }
            .frame(width: 600)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
            .padding(.top, 80)
        }
        .onAppear {
            index = 0
            loadWebItems()
            DispatchQueue.main.async { focused = true }
        }
        // While the palette is up it owns the keyboard. If anything else grabs
        // first responder (switching away and back re-focuses the web composer;
        // see ChatFeedWebView.focusComposer, which also guards on showPalette),
        // take it straight back — and re-assert on app re-activation too, since
        // a focus lost to another app comes back to whoever asks.
        .onChange(of: focused) { _, isFocused in
            if !isFocused && app.showPalette {
                DispatchQueue.main.async { focused = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            DispatchQueue.main.async { focused = true }
        }
        .onChange(of: query) { _, _ in index = 0 }
        .onKeyPress(.downArrow) { index = min(index + 1, rows.count - 1); return .handled }
        .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
        .onExitCommand { close() }
    }

    // Ask the selected instance's web layer what it can offer. Fails soft: with
    // no webview (or a pre-join page, which answers null) the palette still
    // switches servers and connects new ones — just no chat/action rows.
    private func loadWebItems() {
        guard let webView = app.activeWebView else { return }
        webView.evaluateJavaScript(
            "JSON.stringify(window.lchatPaletteItems ? window.lchatPaletteItems() : null)"
        ) { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let items = try? JSONDecoder().decode(PaletteWebItems.self, from: data) else { return }
            web = items
        }
    }

    // Post an activation back to the web layer, which runs the real handler.
    private func runWeb(_ kind: String, _ id: String) {
        guard let webView = app.activeWebView else { return }
        let safe = id
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript(
            "window.lchatPaletteRun && window.lchatPaletteRun('\(kind)', '\(safe)')",
            completionHandler: nil)
    }

    private func activate() {
        let rows = self.rows
        guard index < rows.count else { return }
        pick(rows[index])
    }

    private func pick(_ row: PaletteRow) {
        switch row {
        case .chat(let c):
            runWeb("chat", c.id)
            close()
        case .server(let s):
            app.selection = s.id
            close()
        case .action(let a):
            runWeb("action", a.id)
            close()
        case .connect:
            close()
            app.showAdd = true
        }
    }

    private func close() { app.showPalette = false; query = "" }

    @ViewBuilder
    private func paletteRow(_ row: PaletteRow, inits: [String: String], highlighted: Bool) -> some View {
        switch row {
        case .chat(let c):
            chatRow(c, highlighted: highlighted)
        case .server(let s):
            serverRow(s, initial: inits[s.id] ?? "?", highlighted: highlighted)
        case .action(let a):
            actionRow(a, highlighted: highlighted)
        case .connect:
            connectRow(highlighted: highlighted)
        }
    }

    // A chat on the current server: initials badge coloured by thread id (or the
    // app's glyph for an app-thread), accent dot on the one that's open.
    @ViewBuilder
    private func chatRow(_ c: PaletteChat, highlighted: Bool) -> some View {
        rowShell(highlighted: highlighted, action: { pick(.chat(c)) }) {
            statusDot(current: c.active)
            Text(c.glyph ?? chatInitials(c.name))
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(c.glyph == nil ? .white : .primary)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(c.glyph == nil
                        ? Color(hue: app.hue(for: c.id), saturation: 0.55, brightness: 0.78)
                        : Color.secondary.opacity(0.18)))
            Text(c.name).font(.system(size: 16, weight: .semibold))
        }
    }

    // Another server, TinyStart-style: colour badge with the instance initial,
    // "Switch to <name>" + host.
    @ViewBuilder
    private func serverRow(_ chat: SavedChat, initial: String, highlighted: Bool) -> some View {
        rowShell(highlighted: highlighted, action: { pick(.server(chat)) }) {
            statusDot(current: false)
            Text(initial)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hue: app.hue(for: chat.id), saturation: 0.55, brightness: 0.78)))
            VStack(alignment: .leading, spacing: 1) {
                Text("Switch to \(app.serverName(chat))").font(.system(size: 16, weight: .semibold))
                if let host = chat.origin?.host, host != app.serverName(chat) {
                    Text(host).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func actionRow(_ a: PaletteAction, highlighted: Bool) -> some View {
        rowShell(highlighted: highlighted, action: { pick(.action(a)) }) {
            statusDot(current: false)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.secondary.opacity(0.18))
                Image(systemName: actionSymbol(a.id))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(a.danger == true ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
            .frame(width: 38, height: 38)
            Text(a.label)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(a.danger == true ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
        }
    }

    @ViewBuilder
    private func connectRow(highlighted: Bool) -> some View {
        rowShell(highlighted: highlighted, action: { pick(.connect) }) {
            statusDot(current: false)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.secondary.opacity(0.18))
                Image(systemName: "plus").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary)
            }
            .frame(width: 38, height: 38)
            Text("Connect to a new space…").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary)
        }
    }

    // Chat-name initials, mirroring MacAppState.initials(): one letter for a
    // single-word name, first letters of the first two words otherwise.
    private func chatInitials(_ name: String) -> String {
        let ws = name.split { !($0.isLetter || $0.isNumber) }
        func head(_ w: Substring?) -> String? { w?.first.map { String($0).uppercased() } }
        guard let first = head(ws.first) else { return "?" }
        return ws.count >= 2 ? first + (head(ws[1]) ?? "") : first
    }

    private func actionSymbol(_ id: String) -> String {
        switch id {
        case "new-chat": return "square.and.pencil"
        case "new-group": return "person.2"
        case "invite": return "person.badge.plus"
        case "apps": return "square.grid.2x2"
        case "add-device": return "laptopcomputer.and.iphone"
        case "theme": return "paintpalette"
        case "edit-profile": return "person.crop.circle"
        case "leave": return "rectangle.portrait.and.arrow.right"
        default: return "bolt"
        }
    }

    // Shared row chrome: the highlight background, trailing ↩, padding + button.
    @ViewBuilder
    private func rowShell<Content: View>(highlighted: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                content()
                Spacer(minLength: 8)
                Image(systemName: "return")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .opacity(highlighted ? 1 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(highlighted ? Color.accentColor.opacity(0.22) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func statusDot(current: Bool) -> some View {
        Circle()
            .fill(current ? Color.accentColor : Color.secondary.opacity(0.35))
            .frame(width: 6, height: 6)
    }

    @ViewBuilder
    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.18)))
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}
