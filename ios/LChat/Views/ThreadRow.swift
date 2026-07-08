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
                // DM/self rows wear the member's presence (green online, yellow
                // away — the web list's dot); the ring matches the cell surface.
                .overlay(alignment: .bottomTrailing) {
                    PresenceDot(thread.presence, ring: Color(.systemBackground))
                }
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
                // No recent message → no ghost preview block, so the title
                // centres beside the avatar (the unread pip rides alone).
                if !thread.preview.isEmpty {
                    HStack(spacing: 6) {
                        // Up to two lines, height reserved so chatty rows stay
                        // uniform (à la Mail/Messages) — the web's 2-line clamp.
                        Text(thread.preview)
                            .font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                        Spacer()
                        if thread.unread {
                            Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                        }
                    }
                } else if thread.unread {
                    HStack {
                        Spacer()
                        Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    }
                }
            }
        }
    }
}

// relTime moved to LChatCore (Format) — the Mac thread list uses it too.
