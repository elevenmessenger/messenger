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
            .overlay { LightboxLayer(state: state).ignoresSafeArea() }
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
                                      timestamp: 0, windowNumber: viewer.window!.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53)!
        XCTAssertTrue(viewer.window!.performKeyEquivalent(with: escape), "Escape did not reach the viewer")
        pump(0.4)
        XCTAssertNil(state.photo, "Escape did not dismiss the avatar")
        XCTAssertNil(viewer.hitTest(point), "The closed viewer swallowed chat clicks")
        XCTAssertEqual(measurements.count, before)
    }

    private func findViewer(in view: NSView) -> LightboxContainerView? {
        if let mount = view as? LightboxMountView { return mount.viewer }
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
                .overlay { LightboxLayer(state: app.lightboxes).ignoresSafeArea() }
        }
    }

    func testOpeningAndUpgradingPhotoDoesNotRebuildChat() {
        let (model, thread) = makeModel(history())
        let app = MacAppState()
        let renders = Renders()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [], app: app,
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

    func testOpeningPhotoStartsAwayFromWindowOrigin() throws {
        let state = LightboxState()
        let host = NSHostingView(rootView: Color.white.overlay { LightboxLayer(state: state).ignoresSafeArea() })
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.3)
        let image = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        state.photo = LightboxItem(id: "avatar-origin", name: "Photo", image: image,
                                  sourceFrame: CGRect(x: 700, y: 500, width: 32, height: 32))
        pump(0.04)
        let capture = try XCTUnwrap(findViewer(in: host))
        let bitmap = try XCTUnwrap(capture.bitmapImageRepForCachingDisplay(in: capture.bounds))
        capture.cacheDisplay(in: capture.bounds, to: bitmap)
        var blueX: [Int] = []
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   color.blueComponent > 0.7, color.redComponent < 0.2, color.greenComponent < 0.2 {
                    blueX.append(x)
                }
            }
        }
        XCTAssertFalse(blueX.isEmpty, "The opening photo must be visible")
        if let left = blueX.min() {
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            XCTAssertGreaterThan(CGFloat(left) / scale, 300,
                                 "The photo animated from the window origin instead of its source frame")
        }
    }

    func testPhotoOriginAlignsInHiddenTitleBarWindow() throws {
        let state = LightboxState()
        let host = NSHostingView(rootView: Color.white.ignoresSafeArea().overlay { LightboxLayer(state: state).ignoresSafeArea() })
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(0.3)
        let image = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        // The source and enlarged photo share a centre. Any vertical movement
        // therefore exposes a mismatch between content and viewer coordinates.
        state.photo = LightboxItem(id: "avatar-hidden-titlebar", name: "Photo", image: image,
                                  sourceFrame: CGRect(x: host.bounds.midX - 16, y: host.bounds.midY - 16,
                                                      width: 32, height: 32))
        pump(0.1)
        let capture = try XCTUnwrap(findViewer(in: host))
        let bitmap = try XCTUnwrap(capture.bitmapImageRepForCachingDisplay(in: capture.bounds))
        capture.cacheDisplay(in: capture.bounds, to: bitmap)
        var blueY: [Int] = []
        for y in 0..<bitmap.pixelsHigh {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   color.blueComponent > color.redComponent + 0.3,
                   color.blueComponent > color.greenComponent + 0.3 {
                    blueY.append(y)
                    break
                }
            }
        }
        let top = try XCTUnwrap(blueY.min())
        let bottom = try XCTUnwrap(blueY.max())
        let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        XCTAssertEqual(CGFloat(top + bottom + 1) / (2 * scale), host.bounds.midY, accuracy: 2)
    }

    func testRepeatedAvatarDismissalWithHiddenTitleBarKeepsChatLayoutStable() throws {
        let (model, thread) = makeModel(history())
        let app = MacAppState()
        let measurements = Renders()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [], app: app,
                                  mentionAvatar: { _ in nil })
        let host = NSHostingView(rootView: MeasuredLayout(measurements: measurements) {
            feed.ignoresSafeArea()
                .overlay { LightboxLayer(state: app.lightboxes).ignoresSafeArea() }
        }.environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 900, height: 700),
                         styleMask: [.titled, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(2)
        let viewer = try XCTUnwrap(findViewer(in: host))
        XCTAssertFalse(viewer.window === w,
                       "The viewer must have a separate native window")
        let before = measurements.count
        let started = Date()
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                      timestamp: 0, windowNumber: viewer.window!.windowNumber, context: nil,
                                      characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53)!
        for i in 0..<20 {
            let id = "avatar-\(i)"
            app.lightbox = LightboxItem(id: id, name: "Avatar", image: photo(width: 256).image,
                                       sourceFrame: CGRect(x: 150, y: 200, width: 32, height: 32))
            pump(0.04)
            XCTAssertTrue(viewer.window?.parent === w)
            XCTAssertTrue(viewer.window?.canBecomeKey == true)
            app.lightbox = LightboxItem(id: id, name: "Avatar", image: photo(width: 1024).image,
                                       sourceFrame: CGRect(x: 150, y: 200, width: 32, height: 32))
            pump(0.04)
            XCTAssertTrue(viewer.window!.performKeyEquivalent(with: escape))
            // Duplicate dismissals must not schedule a second teardown.
            _ = viewer.window!.performKeyEquivalent(with: escape)
            pump(0.36)
            XCTAssertNil(app.lightbox)
            XCTAssertFalse(viewer.window?.isVisible == true)
            XCTAssertNil(viewer.window?.parent)
            XCTAssertNil(viewer.hitTest(NSPoint(x: 200, y: 200)))
        }
        XCTAssertEqual(measurements.count, before,
                       "Repeated viewer animation remeasured the chat")
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testWindowSizeProposalsDoNotMeasureTheFeed() {
        let (model, thread) = makeModel(history())
        let measurements = Renders()
        let app = MacAppState()
        let feed = NativeFeedView(model: model, thread: thread, myUserId: "me",
                                  isGroup: false, isActive: true, roster: [], app: app,
                                  mentionAvatar: { _ in nil })
        let controller = NSHostingController(rootView:
            WindowViewport {
                MeasuredLayout(measurements: measurements) { feed }
            }
                .environmentObject(app)
                .frame(minWidth: 820, minHeight: 560))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 1801, height: 1071),
                         styleMask: [.titled, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.contentViewController = controller
        w.orderFront(nil)
        window = w
        pump(2)
        let before = measurements.count
        // Scene windows ask for minimum/ideal sizes when focus and content
        // change. Those probes must not reflow the lazy transcript.
        for width: CGFloat in [0, 300, 820, 1200, 1801, 2200] {
            let size = controller.sizeThatFits(in: CGSize(width: width, height: 560))
            XCTAssertGreaterThanOrEqual(size.width, 820)
            XCTAssertEqual(size.height, 560 + controller.view.safeAreaInsets.top
                           + controller.view.safeAreaInsets.bottom)
            if width == 0 { XCTAssertEqual(size.width, 820) }
        }
        XCTAssertEqual(measurements.count, before,
                       "Window size negotiation remeasured the lazy chat")
    }

    func testViewerAndWindowVisibilityChangesKeepTheFeedResponsive() {
        let (model, thread) = makeModel(history() + [message(900, wall(lines: 30))])
        let (parkedModel, parkedThread) = makeModel(history())
        let app = MacAppState()
        let host = NSHostingView(rootView: WindowViewport {
            ZStack {
                NativeFeedView(model: parkedModel, thread: parkedThread, myUserId: "me",
                               isGroup: false, isActive: false, roster: [], app: app,
                               mentionAvatar: { _ in nil })
                    .opacity(0).allowsHitTesting(false)
                NativeFeedView(model: model, thread: thread, myUserId: "me",
                               isGroup: false, isActive: true, roster: [], app: app,
                               mentionAvatar: { _ in nil })
            }
            .overlay { LightboxLayer(state: app.lightboxes) }
        }.environmentObject(app))
        let w = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 1100, height: 780),
                         styleMask: [.titled, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        window = w
        pump(2)
        let start = Date()
        for index in 0..<20 {
            app.lightbox = photo(width: 300)
            pump(0.04)
            app.lightbox = photo(width: 4032)
            pump(0.04)
            app.lightbox = nil
            pump(0.08)
            // Window occlusion changes lazy-row phases even with no new
            // messages. Exercise that alongside viewport remeasurement and
            // a second chat kept alive behind the active one.
            w.orderOut(nil)
            pump(0.03)
            w.setContentSize(NSSize(width: index.isMultiple(of: 2) ? 900 : 1100,
                                   height: index.isMultiple(of: 2) ? 700 : 780))
            w.orderFront(nil)
            pump(0.12)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 20,
                          "Lazy-row visibility changes starved the main run loop")
        XCTAssertNil(app.lightbox)
        XCTAssertNotNil(Self.feedScrollView(in: host))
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
