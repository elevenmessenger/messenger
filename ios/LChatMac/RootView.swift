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
