import SwiftUI

// Animated-GIF playback for the native Mac feed. BlobImageLoader decodes an
// attachment's decrypted bytes with NSImage(data:), which keeps every GIF
// frame in its bitmap rep — so the cached image animates as-is inside an
// NSImageView (`animates = true`), no second decode and no second cache.
// SwiftUI's Image would flatten it to the first frame, which is exactly what
// the paused state shows (matching the web's canvas-drawn still).

/// Whether the system asks for reduced motion — animated GIFs then start
/// paused (a click still plays them). The web twin is chat.js honouring
/// prefers-reduced-motion in wireGifToggle.
func gifsStartPaused() -> Bool {
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    #else
    // iOS renders GIFs as stills in the native beta feed (the default feed is
    // the web page, which handles reduced motion itself), so nothing to gate.
    return false
    #endif
}

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit

extension NSImage {
    /// Frames in the image's bitmap rep — >1 means it will actually animate.
    /// A still that merely claims image/gif (single-frame GIF) reports 1 and
    /// keeps the ordinary photo behaviour (lightbox on click).
    var gifFrameCount: Int {
        guard let rep = representations.first as? NSBitmapImageRep,
              let n = rep.value(forProperty: .frameCount) as? Int else { return 1 }
        return n
    }
}

/// NSImageView host for an animated GIF; `playing` pauses/resumes (paused
/// shows the first frame). Events pass straight through the AppKit view, so
/// the SwiftUI container keeps the tap toggle, the right-click menu, and
/// drag-out exactly as for still photos.
struct AnimatedGIFView: NSViewRepresentable {
    let image: NSImage
    let playing: Bool

    func makeNSView(context: Context) -> ClickThroughImageView {
        let v = ClickThroughImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.image = image
        v.animates = playing
        // The SwiftUI .frame decides the size — the GIF's intrinsic size must
        // not push the bubble wider than the reserved w/h box.
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }

    func updateNSView(_ v: ClickThroughImageView, context: Context) {
        if v.image !== image { v.image = image }
        v.animates = playing
    }

    // NSImageView is an NSControl, so left it would swallow the clicks the
    // bubble needs; returning nil routes every event to the SwiftUI layer.
    final class ClickThroughImageView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
