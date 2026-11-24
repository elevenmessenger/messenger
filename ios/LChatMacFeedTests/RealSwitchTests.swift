import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

// 🤖 Switching chats in the REAL app: NativeChatView — sidebar, header, the
// outgoing-chat cover, ThreadStore, ChatFeedModel, the socket — against a
// live local server seeded with long chats, links and photos
// (tools/perf/mac-switch.mjs starts it and hands the space over; run it with
// `./tools/dev test macswitch`). The other feed tests mount NativeFeedView
// over a model that never fetches or re-publishes, and they all passed while
// every real switch showed "a small scroll up, then down" (Paul, 2026-11-23).
//
// Judged by the table's own hop recorder (FeedTableCoordinator._testHops):
// once a chat is revealed, anything that moves it without the reader asking.
@MainActor
final class RealSwitchTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() {
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
        super.tearDown()
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }

    private func pump(until done: () -> Bool, timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while !done(), Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    func testSwitchingChatsNeverMovesTheTranscript() throws {
        guard let json = ProcessInfo.processInfo.environment["LCHAT_SWITCH_SPACE"],
              let instance = try? JSONDecoder().decode(SavedInstance.self, from: Data(json.utf8)) else {
            throw XCTSkip("needs a live space: run ./tools/dev test macswitch")
        }
        let app = MacAppState()
        let live = MacSpaceLive(instance: instance)
        let host = NSHostingView(rootView: NativeChatView(instance: instance, live: live)
            .environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 1100, height: 760),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w

        XCTAssertTrue(pump(until: { live.store.threads.filter { !$0.hidden }.count >= 2 }, timeout: 20),
                      "the space's chats never loaded")
        // A link's preview card lands a beat after its row, like a real unfurl.
        for t in live.store.threads {
            NativeFeedModelCache.shared.model(for: instance, thread: t, myUserId: live.store.myUserId)
                ._testUnfurlFetch = { url in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    return LinkPreview(url: url, title: "A linked page",
                                       description: "What the link is about, in a sentence.", imageURL: nil)
                }
        }
        pump(3) // the first chat opens and settles

        // Down the list and back, twice: every chat's first open, then
        // returns to chats already seen.
        let n = live.store.threads.filter { !$0.hidden }.count
        var moved: [String] = []
        var step = 0
        for dir in [1, -1, 1, -1] {
            for _ in 0..<(n - 1) {
                FeedTableCoordinator._testHops = []
                app.cycleChatTick += dir
                pump(2.5)
                step += 1
                moved += FeedTableCoordinator._testHops.map { "switch \(step): \($0)" }
            }
        }
        XCTAssertGreaterThan(step, 3)
        XCTAssertEqual(moved, [], "a revealed chat moved by itself")
    }
}
