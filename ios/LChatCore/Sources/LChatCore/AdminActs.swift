import SwiftUI

// 🤖 What a page of Admin's does when something on it is pressed: the question
// first, then the thing once, then the line that says how it went, which a
// screen reader hears too.
@MainActor
final class AdminActs: ObservableObject {
    @Published fileprivate var asked: (words: AdminWords.Question, run: () async -> String)?
    @Published fileprivate var asking = false
    @Published private(set) var busy = false
    @Published private(set) var said = ""

    func ask(_ words: AdminWords.Question, _ run: @escaping () async -> String) {
        asked = (words, run)
        asking = true
    }

    /// Does it once. `run` hands back what to say, "" for nothing.
    func act(_ run: @escaping () async -> String) {
        guard !busy else { return }
        busy = true
        said = ""
        Task {
            said = await run()
            busy = false
            if !said.isEmpty { AccessibilityNotification.Announcement(said).post() }
        }
    }
}

extension View {
    /// A page of these: the question that's up, and nothing pressed while
    /// something is being done, so the answer is always seen.
    func adminActs(_ acts: AdminActs) -> some View { modifier(AdminActing(acts: acts)) }
}

private struct AdminActing: ViewModifier {
    @ObservedObject var acts: AdminActs
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .buttonStyle(.plain) // rows, as on the iPhone, not a stack of buttons
            #endif
            .allowsHitTesting(!acts.busy)
            .alert(acts.asked?.words.heading ?? "", isPresented: $acts.asking) {
                if let q = acts.asked {
                    Button(q.words.yes, role: q.words.destructive ? .destructive : nil) { acts.act(q.run) }
                    Button(q.words.no, role: .cancel) {}
                }
            } message: { Text(acts.asked?.words.detail ?? "") }
    }
}

/// A line that does something here.
struct AdminButton: View {
    let title: String
    var sub = ""
    var danger = false
    let run: () -> Void

    init(_ title: String, _ sub: String = "", danger: Bool = false, _ run: @escaping () -> Void) {
        (self.title, self.sub, self.danger, self.run) = (title, sub, danger, run)
    }

    var body: some View {
        Button(role: danger ? .destructive : nil, action: run) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(danger ? AnyShapeStyle(ReadableColor.danger) : AnyShapeStyle(.tint))
                if !sub.isEmpty { Text(sub).font(.subheadline).foregroundStyle(.quiet) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }
}
