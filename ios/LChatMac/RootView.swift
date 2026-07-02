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

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 76)
            Divider()
            detail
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
    }

    // Every opened instance stays alive in the ZStack; only the selected one is
    // visible and interactive. A newly-selected instance is added to `activated`,
    // so its webview is created once and then cached (its WebSocket stays live in
    // the background, so switching back shows an up-to-date feed immediately).
    private var detail: some View {
        ZStack {
            ForEach(app.chats) { chat in
                if activated.contains(chat.id) {
                    ChatFeedWebView(chat: chat)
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

    // Fuzzy subsequence match on the friendly name or host, best-scored first — so
    // "cfc" finds "Campbell family chat" (matches at word starts / contiguous runs
    // score higher). Empty query shows everything in saved order.
    private var matches: [SavedChat] {
        let q = query.filter { !$0.isWhitespace }
        guard !q.isEmpty else { return app.chats }
        return app.chats.enumerated()
            .compactMap { i, chat -> (chat: SavedChat, score: Int, order: Int)? in
                let scores = [fuzzyScore(q, app.serverName(chat)),
                              fuzzyScore(q, chat.origin?.host ?? "")].compactMap { $0 }
                guard let best = scores.max() else { return nil }
                return (chat, best, i)
            }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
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
        ZStack(alignment: .top) {
            Color.black.opacity(0.18).ignoresSafeArea()
                .onTapGesture { close() }
            VStack(spacing: 0) {
                TextField("Jump to a server…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .padding(14)
                    .focused($focused)
                    .onSubmit(activate)
                Divider()
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { i, chat in
                            row(title: app.serverName(chat), sub: chat.origin?.host, highlighted: i == index) {
                                app.selection = chat.id; close()
                            }
                        }
                        row(title: "New Chat…", sub: nil, highlighted: index == matches.count) {
                            close(); app.showAdd = true
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 288)
            }
            .frame(width: 460)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.6)))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
            .padding(.top, 92)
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

    @ViewBuilder
    private func row(title: String, sub: String?, highlighted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 8)
                if let sub, sub != title {
                    Text(sub).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(highlighted ? Color.accentColor.opacity(0.22) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
