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
                .frame(width: 340)
                .frame(maxHeight: .infinity)
        }
    }

    private var selectedInstance: SavedInstance? {
        guard let origin = app.selected?.origin?.absoluteString else { return nil }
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
                    ChatFeedWebView(chat: chat, app: app, isActive: chat.id == app.selection)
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

// ⌘K command palette (Tier 1): fuzzy-jump between servers, plus New Chat. Servers
// are native state, so this needs no webview bridge — chats/threads live in the web
// layer and are a later tier. Drawn as an overlay (like the rail tooltip) so it sits
// above the WKWebView feed; type to filter, ↑/↓ to move, ↩ to open, esc to dismiss.
struct CommandPalette: View {
    @EnvironmentObject var app: MacAppState
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool

    // Recency rank for a chat (0 = most recently opened); unopened sort last.
    private func recencyRank(_ chat: SavedChat) -> Int {
        app.recent.firstIndex(of: chat.id) ?? Int.max
    }

    // With no query: most-recently-opened first, then any never-opened in saved
    // order. With a query: fuzzy subsequence match on the friendly name or host,
    // best score first, ties broken by recency — so "cfc" finds "Campbell family
    // chat", and among comparable matches the one used most recently wins.
    private var matches: [SavedChat] {
        let q = query.filter { !$0.isWhitespace }
        let ranked = app.chats.enumerated().map {
            (chat: $0.element, order: $0.offset, recency: recencyRank($0.element))
        }
        if q.isEmpty {
            return ranked
                .sorted { $0.recency != $1.recency ? $0.recency < $1.recency : $0.order < $1.order }
                .map(\.chat)
        }
        return ranked
            .compactMap { r -> (chat: SavedChat, score: Int, order: Int, recency: Int)? in
                let scores = [fuzzyScore(q, app.serverName(r.chat)),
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
    private var rowCount: Int { matches.count + 1 } // servers + "New Chat…"

    var body: some View {
        let inits = app.initials()
        return ZStack(alignment: .top) {
            Color.black.opacity(0.2).ignoresSafeArea()
                .onTapGesture { close() }
            VStack(spacing: 0) {
                // Search field: leading magnifying glass + a big, quiet placeholder.
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Jump to a chat…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 21))
                        .focused($focused)
                        .onSubmit(activate)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 17)
                Divider().opacity(0.5)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { i, chat in
                            row(chat: chat, initial: inits[chat.id] ?? "?", highlighted: i == index) {
                                app.selection = chat.id; close()
                            }
                        }
                        newChatRow(highlighted: index == matches.count) {
                            close(); app.showAdd = true
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 340)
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
        .onAppear { index = 0; DispatchQueue.main.async { focused = true } }
        .onChange(of: query) { _, _ in index = 0 }
        .onKeyPress(.downArrow) { index = min(index + 1, rowCount - 1); return .handled }
        .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
        .onExitCommand { close() }
    }

    private func activate() {
        if index < matches.count {
            app.selection = matches[index].id
            close()
        } else {
            close()
            app.showAdd = true
        }
    }

    private func close() { app.showPalette = false; query = "" }

    // A server row, TinyStart-style: leading status dot, colour badge with the
    // instance initial, name + host, a highlight and a ↩ on the active row.
    @ViewBuilder
    private func row(chat: SavedChat, initial: String, highlighted: Bool, action: @escaping () -> Void) -> some View {
        rowShell(highlighted: highlighted, action: action) {
            statusDot(current: app.selection == chat.id)
            Text(initial)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hue: app.hue(for: chat.id), saturation: 0.55, brightness: 0.78)))
            VStack(alignment: .leading, spacing: 1) {
                Text(app.serverName(chat)).font(.system(size: 16, weight: .semibold))
                if let host = chat.origin?.host, host != app.serverName(chat) {
                    Text(host).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func newChatRow(highlighted: Bool, action: @escaping () -> Void) -> some View {
        rowShell(highlighted: highlighted, action: action) {
            statusDot(current: false)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.secondary.opacity(0.18))
                Image(systemName: "plus").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary)
            }
            .frame(width: 38, height: 38)
            Text("New Chat…").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary)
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
