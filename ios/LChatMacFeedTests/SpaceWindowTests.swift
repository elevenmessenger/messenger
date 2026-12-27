import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Eleven
@testable import LChatCore

@MainActor
final class SpaceWindowTests: XCTestCase {
    func testWindowsShareSpaceDataButKeepNavigationAndViewersIndependent() {
        let originalRecent = MacChatsStore.loadRecent()
        defer { MacChatsStore.saveRecent(originalRecent) }
        let first = MacAppState()
        first.chats = [SavedChat(url: "space-a", name: "A"), SavedChat(url: "space-b", name: "B")]
        first.selection = "space-a"
        let second = MacAppState(sharing: first, selection: "space-b")
        XCTAssertEqual(first.selection, "space-a")
        XCTAssertEqual(second.selection, "space-b")
        XCTAssertFalse(first.lightboxes === second.lightboxes)
        second.nativeOpenThread = "thread-b"
        second.replyLatestTick += 1
        second.feedScrollAnchors["space|thread"] = .init(rowID: 42, fraction: 0.5)
        XCTAssertTrue(first.feedScrollAnchors.isEmpty)
        XCTAssertNil(first.nativeOpenThread)
        XCTAssertEqual(first.replyLatestTick, 0)
        var updates = 0
        let subscription = first.objectWillChange.sink { updates += 1 }
        second.names["space-a"] = "Renamed"
        XCTAssertEqual(first.names["space-a"], "Renamed")
        XCTAssertGreaterThan(updates, 0)
        second.chats.removeLast()
        XCTAssertEqual(first.chats.count, 1)
        withExtendedLifetime(subscription) {}
    }

    /// Settings shows a space with the store its window keeps, and borrowing it
    /// neither starts a socket nor loses it when other spaces come and go.
    func testBorrowingASpacesStoreStartsNothing() {
        let lives = MacSpaceLives()
        let inst = SavedInstance(origin: "https://borrow.invalid", deviceToken: "t", screenName: "Aoife", userPub: "", userPriv: "", myUserId: "a")
        let store = lives.live(for: inst).store
        XCTAssertFalse(lives.live(for: inst).hasSocket)
        lives.retain(only: [inst.id, "https://other.invalid"])
        lives.retain(only: [inst.id])
        XCTAssertTrue(lives.live(for: inst).store === store)
        lives.retain(only: [])
        XCTAssertFalse(lives.live(for: inst).store === store, "gone once it's not in the rail")
    }

    func testDropsForTheSameSpaceStayInTheirOwnWindow() {
        let first = MacAppState(), second = MacAppState(sharing: nil)
        let firstKey = first.paneKey("https://example.invalid")
        let secondKey = second.paneKey("https://example.invalid")
        XCTAssertNotEqual(firstKey, secondKey)
        let router = PaneDropRouter.shared
        let firstToken = UUID(), secondToken = UUID()
        var firstDrops = 0, secondDrops = 0
        router.register(firstKey, token: firstToken) { _, _ in firstDrops += 1 }
        router.register(secondKey, token: secondToken) { _, _ in secondDrops += 1 }
        defer {
            router.unregister(firstKey, token: firstToken)
            router.unregister(secondKey, token: secondToken)
        }
        router.deliver(NSPasteboard(name: .init("SpaceWindowTests")), at: .zero, over: secondKey)
        XCTAssertEqual(firstDrops, 0)
        XCTAssertEqual(secondDrops, 1)
    }

    func testOpeningSpaceReusesWindowAndClosingReleasesState() throws {
        let source = MacAppState()
        let chat = SavedChat(url: "window-test", name: "Test")
        source.chats = [chat]
        let manager = SpaceWindows.shared
        let updates = GentleUpdateReminder()
        weak var state: MacAppState?
        try autoreleasepool {
            manager.open(chat, sharing: source, updates: updates)
            let window = try XCTUnwrap(NSApp.windows.first { manager.state(for: $0)?.selection == chat.id })
            state = manager.state(for: window)
            XCTAssertNotNil(state)
            XCTAssertFalse(state === source)
            manager.open(chat, sharing: source, updates: updates)
            XCTAssertEqual(NSApp.windows.filter { manager.state(for: $0)?.selection == chat.id }.count, 1)
            window.close()
            XCTAssertNil(window.contentView)
        }
        let deadline = Date().addingTimeInterval(2)
        while state != nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(state)
    }
}
