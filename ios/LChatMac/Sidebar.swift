import SwiftUI

// The native sidebar as a Discord/Slack-style server rail: one circular icon per
// saved instance (an initial for now; server images come later), selected icon
// morphs to a squircle with a leading pill indicator, and a trailing "+" adds one.
// Threads *within* an instance are still handled by the web UI — this rail is the
// native "which instance" switch. Hovering an icon publishes its name + position
// via RailTooltipKey, which RootView draws as an instant flyout to the right.
struct Sidebar: View {
    @EnvironmentObject var app: MacAppState

    var body: some View {
        let inits = railInitials()
        return ScrollView {
            VStack(spacing: 10) {
                ForEach(app.chats) { chat in
                    ServerIcon(
                        initial: inits[chat.id] ?? "?",
                        hue: hue(for: chat.id),
                        selected: app.selection == chat.id,
                        tooltip: app.serverName(chat)
                    ) { app.selection = chat.id }
                    .contextMenu {
                        Button("Remove", role: .destructive) { app.remove(chat) }
                    }
                }
                addButton
            }
            // Top inset clears the floating traffic-light controls (title bar hidden).
            .padding(.top, 34)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
        }
        .task(id: app.chats) { await loadNames() }
    }

    private var addButton: some View {
        Button { app.showAdd = true } label: {
            Image(systemName: "plus")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 46, height: 46)
                .background(
                    RoundedRectangle(cornerRadius: 23, style: .continuous)
                        .fill(Color.secondary.opacity(0.15))
                )
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .railTooltip("Add a chat")
    }

    // Rail initials: one letter per instance, bumped to two when another instance
    // shares the same first letter — using the first letters of the first two WORDS,
    // so "lchat.run.garden" → "LR" and "lchat testing" → "LT", while single-word
    // "lchat" stays "L". Words split on any non-alphanumeric (spaces, dots, …).
    private func railInitials() -> [String: String] {
        func words(_ chat: SavedChat) -> [Substring] {
            app.serverName(chat).split { !($0.isLetter || $0.isNumber) }
        }
        func head(_ w: Substring?) -> String? {
            w?.first.map { String($0).uppercased() }
        }
        var firstCount: [String: Int] = [:]
        for chat in app.chats {
            if let h = head(words(chat).first) { firstCount[h, default: 0] += 1 }
        }
        var out: [String: String] = [:]
        for chat in app.chats {
            let ws = words(chat)
            guard let first = head(ws.first) else { out[chat.id] = "?"; continue }
            if (firstCount[first] ?? 0) > 1, ws.count >= 2, let second = head(ws[1]) {
                out[chat.id] = first + second
            } else {
                out[chat.id] = first
            }
        }
        return out
    }

    // A stable hue per instance so icons are distinguishable across launches
    // (String.hashValue is randomised per process, so roll a small FNV-ish hash).
    private func hue(for s: String) -> Double {
        var h: UInt64 = 5381
        for b in s.utf8 { h = (h &* 33) &+ UInt64(b) }
        return Double(h % 360) / 360.0
    }

    // Group-name lookup for the icon initial + tooltip. /api/group is public (no
    // token) — the instance name is server-known metadata, not E2EE content — so
    // this works for new-format chats too (where `session` is nil), and gives the
    // friendly name instead of the host. Falls back to the host until it loads.
    private func loadNames() async {
        for chat in app.chats {
            guard let base = chat.origin else { continue }
            let name = await LChatAPI(baseURL: base, token: chat.session?.token ?? "").groupName()
            if !name.isEmpty { app.names[chat.id] = name }
        }
    }
}

// One server-rail icon. Circle by default; on hover/selection it morphs toward a
// squircle and grows a leading pill indicator, the way Slack/Discord rails do.
private struct ServerIcon: View {
    let initial: String
    let hue: Double
    let selected: Bool
    let tooltip: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(initial)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(
                    RoundedRectangle(cornerRadius: selected || hovered ? 15 : 23, style: .continuous)
                        .fill(Color(hue: hue, saturation: 0.55, brightness: 0.78))
                )
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: 4, height: selected ? 28 : (hovered ? 12 : 0))
                }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.18), value: selected)
        .animation(.snappy(duration: 0.18), value: hovered)
        .background(RailTooltipEmitter(text: tooltip, active: hovered))
    }
}

// Publishes the hovered view's tooltip text + vertical midpoint (in the rail
// coordinate space) so RootView can draw the flyout. Contributes nothing when the
// view isn't hovered.
private struct RailTooltipEmitter: View {
    let text: String
    let active: Bool

    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: RailTooltipKey.self,
                value: active ? RailTooltipInfo(text: text, y: geo.frame(in: .named(RailTooltip.space)).midY) : nil
            )
        }
    }
}

// Owns its own hover state for views (like the "+" button) that don't already
// track one; mirrors ServerIcon's emitter otherwise.
private struct RailTooltipHover: ViewModifier {
    let text: String
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .onHover { hovered = $0 }
            .background(RailTooltipEmitter(text: text, active: hovered))
    }
}

private extension View {
    func railTooltip(_ text: String) -> some View { modifier(RailTooltipHover(text: text)) }
}
