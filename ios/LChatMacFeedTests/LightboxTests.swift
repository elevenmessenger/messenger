import AppKit
import SwiftUI
import XCTest

@testable import Eleven
@testable import LChatCore

@MainActor
final class LightboxTests: MacFeedTestCase {
    private final class Renders {
        var count = 0
    }

    private struct MeasuredLayout: Layout {
        let measurements: Renders

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews,
                          cache: inout ()) -> CGSize {
            measurements.count += 1
            return subviews[0].sizeThatFits(proposal)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    func testAvatarAnimationDoesNotRemeasureWindowAndClosedViewerPassesClicksThrough() {
        let state = LightboxState()
        let measurements = Renders()
        let host = NSHostingView(rootView: MeasuredLayout(measurements: measurements) {
            HStack {
                Color.gray.frame(width: 76)
                Color.white
            }
            .overlay { LightboxLayer(state: state) }
        })
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.3)
        guard let viewer = findViewer(in: host) else { return XCTFail("No viewer container") }
        let point = NSPoint(x: 100, y: 100)
        XCTAssertNil(viewer.hitTest(point))
        let before = measurements.count
        let frame = w.frame

        // The top-of-column avatar is a 34pt circle backed by a 256px image.
        let image = photo(width: 256).image
        state.photo = LightboxItem(id: "avatar|test", name: "Test avatar", image: image,
                                  sourceFrame: CGRect(x: 92, y: 18, width: 34, height: 34))
        pump(0.6)
        XCTAssertNotNil(viewer.hitTest(point))
        XCTAssertEqual(measurements.count, before,
                       "The avatar's animation escaped into the window's layout tree")
        XCTAssertEqual(w.frame, frame)
        XCTAssertEqual(viewer.subviews.first?.frame.size, viewer.bounds.size)

        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                      timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53)!
        XCTAssertTrue(w.performKeyEquivalent(with: escape), "Escape did not reach the viewer")
        pump(0.4)
        XCTAssertNil(state.photo, "Escape did not dismiss the avatar")
        XCTAssertNil(viewer.hitTest(point), "The closed viewer swallowed chat clicks")
        XCTAssertEqual(measurements.count, before)
    }

    private func findViewer(in view: NSView) -> LightboxContainerView? {
        if let viewer = view as? LightboxContainerView { return viewer }
        return view.subviews.lazy.compactMap { self.findViewer(in: $0) }.first
    }

    private struct ChatSurface: View {
        @EnvironmentObject var app: MacAppState
        let renders: Renders
        let feed: AnyView

        var body: some View {
            let _ = { renders.count += 1 }()
            // Read app state, as RootView and each parked chat do.
            feed.opacity(app.showPalette ? 0.5 : 1)
                .overlay { LightboxLayer(state: app.lightboxes) }
        }
    }

    func testOpeningAndUpgradingPhotoDoesNotRebuildChat() {
        let (model, thread) = makeModel(history())
        let app = MacAppState()
        let renders = Renders()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [],
                                  mentionAvatar: { _ in nil })
        let host = NSHostingView(rootView: ChatSurface(renders: renders, feed: AnyView(feed))
            .environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(2)
        let before = renders.count
        let started = Date()

        // The chat first opens a thumbnail, then upgrades the same item to
        // the full image while the viewer's spring animation is in flight.
        app.lightbox = photo(width: 300)
        pump(0.05)
        app.lightbox = photo(width: 4032)
        pump(0.6)
        XCTAssertNotNil(app.lightbox)
        XCTAssertEqual(renders.count, before, "Opening a photo invalidated the chat root")

        w.setContentSize(NSSize(width: 1100, height: 780))
        pump(0.2)
        app.lightbox = nil
        pump(0.4)
        XCTAssertEqual(renders.count, before, "Closing a photo invalidated the chat root")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5,
                          "The viewer starved the main run loop during presentation or resize")
    }

    private func photo(width: CGFloat) -> LightboxItem {
        let image = NSImage(size: NSSize(width: width, height: width * 0.75),
                            flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        return LightboxItem(id: "photo", name: "Test photo", image: image,
                            sourceFrame: CGRect(x: 200, y: 300, width: 300, height: 225))
    }
}
