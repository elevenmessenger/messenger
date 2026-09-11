import LChatCore
import SwiftUI
import AVKit
import Combine

final class LightboxState: ObservableObject {
    @Published var dismissRequest = 0
    @Published var photo: LightboxItem?
    @Published var video: VideoLightboxItem?
    @Published var youtube: YouTubeLightboxItem?

    var isPresented: Bool { photo != nil || video != nil || youtube != nil }
}

// The viewer has its own native window. A nested NSHostingView still shares
// AppKit layout invalidation and hit testing with SwiftUI's scene hosting view.
// A child window follows the chat window without participating in its layout.
struct LightboxLayer: NSViewRepresentable {
    let state: LightboxState

    func makeNSView(context: Context) -> LightboxMountView {
        LightboxMountView(state: state)
    }

    func updateNSView(_ view: LightboxMountView, context: Context) {
        view.update(state: state)
    }

    static func dismantleNSView(_ view: LightboxMountView, coordinator: ()) {
        view.detach()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LightboxMountView,
                     context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

final class LightboxPanel: NSPanel {
    var onEscape: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onEscape?() }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class LightboxMountView: NSView {
    let viewer: LightboxContainerView
    private(set) var panel: LightboxPanel?
    private var state: LightboxState
    private var observation: AnyCancellable?
    private var resizeObservation: NSObjectProtocol?
    private weak var previousResponder: NSResponder?

    init(state: LightboxState) {
        self.state = state
        viewer = LightboxContainerView(state: state)
        super.init(frame: .zero)
        observeState()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(state: LightboxState) {
        guard self.state !== state else { return }
        self.state = state
        viewer.update(state: state)
        observeState()
        syncPresentation()
    }

    private func observeState() {
        observation = state.objectWillChange.sink { [weak self] in
            // @Published sends before the new value is installed. Also leave
            // the avatar button's AppKit tracking before presenting a window.
            DispatchQueue.main.async { self?.syncPresentation() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { return }
        let panel = LightboxPanel(contentRect: .zero, styleMask: [.borderless],
                                  backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.onEscape = { [weak self] in self?.state.dismissRequest += 1 }
        panel.contentView = viewer
        self.panel = panel
        resizeObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self] _ in self?.syncFrame() }
        syncFrame()
        syncPresentation()
    }

    private func syncFrame() {
        guard let window, let content = window.contentView else { return }
        let frame = window.convertToScreen(content.convert(content.bounds, to: nil))
        panel?.setFrame(frame, display: true)
    }

    private func syncPresentation() {
        guard let window, let panel else { return }
        if state.isPresented {
            guard !panel.isVisible else { return }
            previousResponder = window.firstResponder
            syncFrame()
            window.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
        } else if panel.isVisible {
            let restoreFocus = panel.isKeyWindow
            window.removeChildWindow(panel)
            panel.orderOut(nil)
            if restoreFocus {
                window.makeKey()
                window.makeFirstResponder(previousResponder)
            }
            previousResponder = nil
        }
    }

    func detach() {
        if let resizeObservation { NotificationCenter.default.removeObserver(resizeObservation) }
        resizeObservation = nil
        if let panel { panel.parent?.removeChildWindow(panel) }
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        previousResponder = nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class LightboxContainerView: NSView {
    private var state: LightboxState
    private let host: NSHostingView<LightboxContent>

    init(state: LightboxState) {
        self.state = state
        host = NSHostingView(rootView: LightboxContent(state: state))
        super.init(frame: .zero)
        host.sizingOptions = []
        // Source frames use the full content window, including the hidden
        // title bar. Do not inset this independent hosting tree a second time.
        host.safeAreaRegions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(state: LightboxState) {
        guard self.state !== state else { return }
        self.state = state
        host.rootView = LightboxContent(state: state)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        state.isPresented && host.performKeyEquivalent(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        state.isPresented ? super.hitTest(point) : nil
    }
}

private struct LightboxContent: View {
    @ObservedObject var state: LightboxState

    var body: some View {
        ZStack {
            if let item = state.photo {
                LightboxOverlay(item: item, dismissRequest: state.dismissRequest) {
                    if state.photo?.id == item.id { state.photo = nil }
                }
                .id(item.id)
            }
            if let item = state.video {
                VideoLightboxOverlay(item: item, dismissRequest: state.dismissRequest) { state.video = nil }
            }
            if let item = state.youtube {
                YouTubeLightboxOverlay(item: item, dismissRequest: state.dismissRequest) { state.youtube = nil }
            }
        }
    }
}

// The native lightbox. A clicked photo zooms OUT FROM ITS BUBBLE to the middle
// of the window over a fade-to-black scrim (the web lightbox's feel), shown at
// actual size and only scaled down when it would exceed the viewport (with a
// margin). Held in memory — deliberately NOT QuickLook, which would silently
// write the decrypted bytes to disk.
//
// Pinch to zoom, drag to pan, double-click to toggle — hand-rolled because
// not-QuickLook means not inheriting them (iOS's feed taps DO go through
// Quick Look, so it has all three already; this keeps the two in step). The
// media view's viewer carries the same gestures.
struct LightboxItem: Identifiable {
    let id: String          // blob id
    let name: String?
    let image: NSImage
    let sourceFrame: CGRect // the thumbnail's window frame — where the zoom starts
}

struct LightboxOverlay: View {
    let item: LightboxItem
    var dismissRequest: Int = 0
    let onClose: () -> Void

    // Drives both the scrim fade and the zoom; flipped on with a spring in
    // onAppear, off + delayed teardown on close (so the zoom-back is visible).
    @State private var closing = false
    @State private var shown = false
    // Live gesture values plus what they settle to, so a second pinch picks
    // up where the last left off.
    @State private var scale: CGFloat = 1
    @State private var steadyScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var steadyOffset: CGSize = .zero

    private let margin: CGFloat = 40
    private let maxScale: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(shown ? 0.82 : 0)
                    .onTapGesture { close() }

                let target = targetRect(in: geo.size)
                let src = item.sourceFrame
                Image(nsImage: item.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: shown ? target.width : src.width,
                           height: shown ? target.height : src.height)
                    .clipShape(RoundedRectangle(cornerRadius: shown ? 6 : 18, style: .continuous))
                    .shadow(color: .black.opacity(shown ? 0.5 : 0), radius: 30, y: 8)
                    .scaleEffect(scale)
                    .position(x: shown ? target.midX : src.midX,
                              y: shown ? target.midY : src.midY)
                    .offset(offset)
                    .gesture(magnify.simultaneously(with: pan))
                    .onTapGesture(count: 2) { toggleZoom() }
                    // A single click still dismisses — but only at 1×, or
                    // every click while reading a zoomed screenshot would
                    // close the photo out from under you.
                    .onTapGesture { if scale <= 1 { close() } }

                if shown {
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            Text(item.name ?? "Photo")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                            Button("Done") { close() }
                                .keyboardShortcut(.cancelAction)
                                .arrowCursor()
                        }
                        .padding(.bottom, 14)
                    }
                    .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: dismissRequest) { _, _ in close() }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { shown = true }
        }
    }

    // Actual size, scaled down only when it exceeds the viewport minus a
    // margin (never scaled UP past 1:1 — a small photo shows small), centred.
    private func targetRect(in viewport: CGSize) -> CGRect {
        let size = item.image.size
        guard size.width > 0, size.height > 0 else {
            return CGRect(x: viewport.width / 2, y: viewport.height / 2, width: 0, height: 0)
        }
        let scale = min(1,
                        (viewport.width - margin * 2) / size.width,
                        (viewport.height - margin * 2) / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h)
    }

    // Trackpad pinch. Clamped at 1 (fitted) so a photo can't shrink away.
    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(steadyScale * value.magnification, 1), maxScale)
            }
            .onEnded { _ in
                steadyScale = scale
                if scale <= 1 { resetPan() }
            }
    }

    // Drag pans, but only while zoomed — at 1× a drag would slide the fitted
    // photo off its own scrim.
    private var pan: some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = CGSize(width: steadyOffset.width + value.translation.width,
                                height: steadyOffset.height + value.translation.height)
            }
            .onEnded { _ in steadyOffset = offset }
    }

    private func toggleZoom() {
        withAnimation(.easeOut(duration: 0.18)) {
            if scale > 1 {
                resetZoom()
            } else {
                scale = 2.5
                steadyScale = 2.5
            }
        }
    }

    private func resetZoom() {
        scale = 1
        steadyScale = 1
        resetPan()
    }

    private func resetPan() {
        offset = .zero
        steadyOffset = .zero
    }

    private func close() {
        guard !closing else { return }
        closing = true
        // Unzoom as part of the dismissal, or the fly-back to the bubble
        // starts from a transform the thumbnail never had.
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            resetZoom()
            shown = false
        }
        // Tear down once the zoom-back has played.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onClose() }
    }
}

// A clicked video, decrypted in memory and ready to play. Retains the
// MemoryVideoAsset loader — AVAssetResourceLoader only holds it weakly.
struct VideoLightboxItem: Identifiable {
    let id: String            // blob id
    let name: String?
    let player: AVPlayer
    let loader: MemoryVideoAsset
    let videoSize: CGSize     // payload w/h, for the target frame
    let sourceFrame: CGRect   // the card's window frame — where the zoom starts
}

// The video lightbox: same zoom-out-of-the-bubble over black as the photo one,
// with an AVKit player that autoplays on arrival and never touches disk.
struct VideoLightboxOverlay: View {
    let item: VideoLightboxItem
    var dismissRequest: Int = 0
    let onClose: () -> Void

    @State private var shown = false
    private let margin: CGFloat = 40

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(shown ? 0.82 : 0)
                    .onTapGesture { close() }

                let target = targetRect(in: geo.size)
                let src = item.sourceFrame
                PlayerView(player: item.player)
                    .frame(width: shown ? target.width : src.width,
                           height: shown ? target.height : src.height)
                    .clipShape(RoundedRectangle(cornerRadius: shown ? 6 : 18, style: .continuous))
                    .shadow(color: .black.opacity(shown ? 0.5 : 0), radius: 30, y: 8)
                    .position(x: shown ? target.midX : src.midX,
                              y: shown ? target.midY : src.midY)

                if shown {
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            Text(item.name ?? "Video")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                            Button("Done") { close() }
                                .keyboardShortcut(.cancelAction)
                                .arrowCursor()
                        }
                        .padding(.bottom, 14)
                    }
                    .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: dismissRequest) { _, _ in close() }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { shown = true }
            item.player.play()
        }
    }

    // The video at its natural size, scaled down only past viewport − margin.
    private func targetRect(in viewport: CGSize) -> CGRect {
        let size = item.videoSize.width > 0 ? item.videoSize : CGSize(width: 1280, height: 720)
        let scale = min(1,
                        (viewport.width - margin * 2) / size.width,
                        (viewport.height - margin * 2) / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h)
    }

    private func close() {
        item.player.pause()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onClose() }
    }
}

extension View {
    // Buttons over the lightbox scrim inherit the I-beam from the text system
    // (or the embed webview) beneath — and WebKit re-asserts its cursor on
    // every mouse move, so a push/pop loses the fight. Continuous set() wins
    // every tick while hovering. (SwiftUI's pointerStyle needs macOS 15; this
    // is the 14-compatible spelling.)
    func arrowCursor() -> some View {
        onContinuousHover { phase in
            if case .active = phase { NSCursor.arrow.set() }
        }
    }
}

// A clicked YouTube card, lifted into the lightbox.
struct YouTubeLightboxItem: Identifiable {
    let videoID: String
    let start: Int
    let sourceFrame: CGRect
    var id: String { videoID }
}

// The YouTube lightbox: the same zoom-out-of-the-bubble over black, hosting
// the shared embed (YouTubeEmbedView) at 16:9 capped to the viewport.
struct YouTubeLightboxOverlay: View {
    let item: YouTubeLightboxItem
    var dismissRequest: Int = 0
    let onClose: () -> Void

    @State private var shown = false
    // Done kills the PLAYER first (the embed webview is swapped for a black
    // stand-in, so audio stops instantly), then the stand-in animates back to
    // the bubble — a video still talking through its own exit is wrong.
    @State private var stopped = false
    private let margin: CGFloat = 48

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(shown ? 0.82 : 0)
                    .onTapGesture { close() }

                let target = targetRect(in: geo.size)
                let src = item.sourceFrame
                Group {
                    if stopped {
                        Color.black
                    } else {
                        YouTubeEmbedView(id: item.videoID, start: item.start)
                    }
                }
                .frame(width: shown ? target.width : src.width,
                       height: shown ? target.height : src.height)
                .clipShape(RoundedRectangle(cornerRadius: shown ? 8 : 18, style: .continuous))
                .shadow(color: .black.opacity(shown ? 0.5 : 0), radius: 30, y: 8)
                .position(x: shown ? target.midX : src.midX,
                          y: shown ? target.midY : src.midY)

                if shown {
                    VStack {
                        Spacer()
                        Button("Done") { close() }
                            .keyboardShortcut(.cancelAction)
                            .arrowCursor()
                            .padding(.bottom, 14)
                    }
                    .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea()
        .onChange(of: dismissRequest) { _, _ in close() }
        .onAppear {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { shown = true }
        }
    }

    // 16:9 at the largest size the viewport allows (with margin) — YouTube has
    // no "natural size" worth honouring beyond its aspect.
    private func targetRect(in viewport: CGSize) -> CGRect {
        let w = min(viewport.width - margin * 2, (viewport.height - margin * 2) * 16 / 9)
        let h = w * 9 / 16
        return CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h)
    }

    private func close() {
        stopped = true // tear the webview down NOW — sound stops before the zoom-back
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onClose() }
    }
}

// AVKit's real AVPlayerView, wrapped directly. NOT SwiftUI's VideoPlayer: its
// _AVKit_SwiftUI overlay aborts in the Swift runtime (getSuperclassMetadata)
// instantiating its view class on macOS 15 — crashed the app the moment the
// lightbox rendered. The AppKit view is also the more Mac-assed control set.
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
