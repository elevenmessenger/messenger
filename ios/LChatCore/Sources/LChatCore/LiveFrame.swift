import SwiftUI

// 🤖 A card's live `.global` frame, for the Mac lightbox zoom-out (issue #580).
//
// The image / video / YouTube cards need the thumbnail's window frame ONLY at
// tap time, and ONLY on the Mac (the lightbox zooms out from it — iOS ignores
// the value entirely: every `onImageTap` consumer takes `_`).
//
// The frame was tracked with a GeometryReader + `onChange(of:)`. That's a
// continuous observation of a value that changes on EVERY layout pass — and a
// chat open runs several layout passes per displayed frame (scroll-settle pin,
// avatar spring, composer inset, keyboard), so the frame changes several times
// per frame and SwiftUI flags "onChange(of: CGRect) action tried to update
// multiple times per frame": real main-thread layout churn (a #580 stall
// suspect). Moving the write off @State was NOT enough — the loop wasn't
// self-invalidation, it's that we were observing a high-frequency value at all.
//
// So the tracker is compiled out on iOS (the value is dead there) via
// `trackingFrame(into:)`, and kept on macOS where the lightbox needs it. The
// holder stays a plain reference so the write never invalidates the view.
// Only ever touched on the main actor (SwiftUI view code), hence @MainActor.
@MainActor
final class LiveFrame {
    var rect: CGRect = .zero
}

extension View {
    /// Keep `holder.rect` current with this view's `.global` frame — macOS only
    /// (the only platform that reads it; see LiveFrame). A no-op on iOS, which
    /// is what removes the layout-churn `onChange(of: CGRect)` there.
    func trackingFrame(into holder: LiveFrame) -> some View {
        #if os(macOS)
        background(GeometryReader { g in
            Color.clear
                .onAppear { holder.rect = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in holder.rect = f }
        })
        #else
        self
        #endif
    }
}
