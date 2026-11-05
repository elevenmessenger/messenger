import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// 🤖 After the machine sleeps, every connection it held is dead, but nothing
// says so: the next request reuses a pooled connection and waits out the full
// 60s timeout, and a socket waits for its retry timer. A MacBook Air ledger
// (2026-10/11) showed the pattern: /api/messages stalling 28–60s in bursts at
// 02:09, 03:34, 04:32 and 09:09, i.e. on wake, each one a chat open taking
// that long.
//
// On wake (Mac) or coming to the foreground (iPhone), SystemWake flushes the
// HTTP connection pools so the next request opens a fresh connection, then
// posts `didWake` so every ChatSocket reconnects now instead of on its own
// schedule. Installed once, by the first ChatSocket.
public enum SystemWake {
    public static let didWake = Notification.Name("lchat.systemWake")

    private static let installLock = NSLock()
    private static var installed = false

    static func installOnce() {
        installLock.lock()
        defer { installLock.unlock() }
        guard !installed else { return }
        installed = true
        #if os(macOS)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in fire() }
        #else
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { _ in fire() }
        #endif
    }

    /// What a wake does; internal so tests can drive it without sleeping a Mac.
    static func fire() {
        // flush: future requests open new connections (Apple: "ensures that
        // future requests occur on a new TCP connection").
        LChatAPI.sharedSession.flush {}
        URLSession.shared.flush {}
        NotificationCenter.default.post(name: didWake, object: nil)
    }
}
