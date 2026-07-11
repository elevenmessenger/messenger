import SwiftUI

// A DM partner renamed themself while I hold my own name for them (#577): a
// slim inline row between the header and the feed — occupying layout space,
// never floating — offering the choice once. Renders nothing when there's
// nothing to ask. The native twin of the web's #rename-banner (shell.js);
// the same choice also lives on the member's profile card.
public struct RenameBanner: View {
    @ObservedObject var store: ThreadStore
    let thread: ChatThread

    public init(store: ThreadStore, thread: ChatThread) {
        self.store = store
        self.thread = thread
    }

    private var other: String? {
        guard thread.kind == "dm" else { return nil }
        return thread.members.first { $0 != store.myUserId }
    }

    public var body: some View {
        if let other, let notice = store.renameNotice(for: other) {
            HStack(spacing: 10) {
                (Text(notice.from).bold() + Text(" now goes by ") + Text(notice.to).bold())
                    .font(.subheadline)
                    .lineLimit(1)
                Button("Use \(notice.to)") {
                    Task { await store.resolveRename(uid: other, keep: false) }
                }
                Button("Keep \(notice.from)") {
                    Task { await store.resolveRename(uid: other, keep: true) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
        }
    }
}
