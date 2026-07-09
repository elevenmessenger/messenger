import SwiftUI
import AppKit

// The within-window blur Messages.app uses for its chat header and composer
// footer: an NSVisualEffectView blending WITHIN the window, so it frosts
// whatever scrolls behind it in the same window. Over a feed that sits on the
// plain window background this matches the transcript exactly at rest — a blur
// of a solid colour IS that colour — and only reveals itself as glass when
// messages pass beneath. The windowBackground tint on top pulls the material's
// own luminance shift back to the feed's hue without killing the ghosting.
struct FrostedBand: View {
    var body: some View {
        WithinWindowBlur()
            .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.55))
    }
}

private struct WithinWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .withinWindow
        v.material = .headerView
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
