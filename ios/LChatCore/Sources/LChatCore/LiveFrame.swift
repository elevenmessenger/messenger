import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// 🤖 A card's live window frame, read at tap time — the lightbox zooms out
// from it on both platforms (Mac: issue #580; iOS: the same zoom).
//
// The frame must NOT be tracked with a GeometryReader + `onChange(of:)`:
// that's a continuous observation of a value that changes on EVERY layout
// pass — and a chat open runs several layout passes per displayed frame
// (scroll-settle pin, avatar spring, composer inset, keyboard), so SwiftUI
// flags "onChange(of: CGRect) action tried to update multiple times per
// frame": real main-thread layout churn (a #580 stall suspect). Moving the
// write off @State was NOT enough — the loop wasn't self-invalidation, it's
// that we were observing a high-frequency value at all.
//
// So on iOS nothing observes anything: a passive UIView sits in the card's
// background and `rect` asks IT for its window frame only at the moment of
// the tap. macOS keeps the GeometryReader tracker (AppKit backing views
// aren't reachable the same way there, and the Mac feed never hit the churn).
// The holder stays a plain reference so no write ever invalidates the view.
// Only ever touched on the main actor (SwiftUI view code), hence @MainActor.
@MainActor
final class LiveFrame {
    #if canImport(UIKit)
    weak var anchor: UIView?
    var rect: CGRect {
        guard let anchor, anchor.window != nil else { return .zero }
        return anchor.convert(anchor.bounds, to: nil) // window coords == SwiftUI .global
    }
    #else
    var rect: CGRect = .zero
    #endif
}

extension View {
    /// Keep `holder.rect` answerable with this view's window frame. macOS
    /// tracks it reactively; iOS plants a passive anchor view and computes the
    /// frame lazily at tap time (no `onChange(of: CGRect)` layout churn — see
    /// LiveFrame).
    func trackingFrame(into holder: LiveFrame) -> some View {
        #if os(macOS)
        return background(GeometryReader { g in
            Color.clear
                .onAppear { holder.rect = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in holder.rect = f }
        })
        #else
        return background(FrameAnchor(holder: holder))
        #endif
    }
}

#if canImport(UIKit)
// The passive anchor: fills the card (as its background), never draws, never
// participates in touch — exists only so LiveFrame can convert its bounds to
// window coordinates on demand.
private struct FrameAnchor: UIViewRepresentable {
    let holder: LiveFrame

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        holder.anchor = v
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        holder.anchor = v
    }
}
#endif
