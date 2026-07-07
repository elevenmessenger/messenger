import LChatCore
import SwiftUI

// One chat row's content — extracted so the UIKit list (ThreadListCollection) can
// render it inside a UICollectionViewListCell via UIHostingConfiguration. Pure
// presentation; the cell owns the highlight/selection chrome.
struct ThreadRow: View {
    let thread: ChatThread

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: thread.title, size: 44, source: thread.avatar)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(thread.title).font(.headline).lineLimit(1)
                    if let badge = thread.badge {
                        AgentBadge(badge)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        if thread.pinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Pinned")
                        }
                        if thread.lastAt > 0 {
                            Text(relTime(thread.lastAt)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 6) {
                    // Up to two lines of preview, height reserved so every row is the
                    // same height (à la Mail/Messages) — mirrors the web list's 2-line clamp.
                    Text(thread.preview.isEmpty ? " " : thread.preview)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                    Spacer()
                    if thread.unread {
                        Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    }
                }
            }
        }
    }
}

// relTime moved to LChatCore (Format) — the Mac thread list uses it too.
