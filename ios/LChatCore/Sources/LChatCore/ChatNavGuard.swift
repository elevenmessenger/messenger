import Foundation

// 🤖 Navigation push guard (issue #580, iOS threading).
//
// The chat list pushes a chat with `path.append(.thread(id))`. That append is
// unguarded, and a `NavigationStack` path is an ARRAY — it holds duplicates
// happily. When the main thread stalls (the layout-loop / socket-churn hangs
// we're chasing), a member's taps on a row don't visually commit, so they tap
// again… and every tap already ran `append`. When the stack finally commits it
// holds two (or more) identical `.thread(id)` entries, and "back" surfaces a
// phantom second copy of the same chat.
//
// The fix is idempotence: only push when the target chat isn't already on top
// of the stack, collapsing queued taps to a single push. This mirrors the guard
// the notification-tap path already uses (`path.last != .thread(id)` in
// RootView.routeNotificationTap). Kept as a pure helper so it's unit-testable
// without the SwiftUI/UIKit runtime the bug actually lives in.
public enum ChatNavGuard {
    /// Whether tapping into `threadID` should push a new chat screen, given the
    /// thread currently on top of the navigation stack (`nil` = the top isn't a
    /// chat, e.g. the chat list itself).
    public static func shouldPush(threadID: String, topThreadID: String?) -> Bool {
        topThreadID != threadID
    }
}
