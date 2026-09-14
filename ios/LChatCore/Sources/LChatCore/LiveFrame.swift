import SwiftUI
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#else
import UIKit
#endif

// 🤖 A view's live window frame, read on demand — the lightbox zooms out from
// it (Mac & iOS), and the Mac's swipe / window-drag monitors test hit points
// against it. Every consumer reads at tap/event time; NOTHING needs a
// continuously-updated value.
//
// The frame must NOT be tracked with a GeometryReader + `onChange(of:)`: that's
// a continuous observation of a value that changes on EVERY layout pass. A chat
// open runs several passes per displayed frame (scroll-settle pin, avatar
// spring, composer inset, keyboard) and — on macOS — a window maximise/restore
// animates the window frame across many passes, so SwiftUI flags
// "onChange(of: CGRect) action tried to update multiple times per frame": real
// main-thread layout churn (the #580 stall on iOS; the #899 resize churn on
// Mac). Moving the write off @State was NOT enough — the loop wasn't
// self-invalidation, it's that we were observing a high-frequency value at all.
//
// So nothing observes anything on either platform: a passive backing view sits
// in the tracked view's background and `rect` asks IT for its window frame only
// at the moment it's needed. The holder stays a plain reference so no write
// ever invalidates the view. Only ever touched on the main actor (SwiftUI view
// code / AppKit event monitors), hence @MainActor.
@MainActor
public final class LiveFrame {
    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    weak var anchor: NSView?
    public var window: NSWindow? { anchor?.window }
    /// The anchor's frame in SwiftUI `.global` space. AppKit window coords are
    /// bottom-left; SwiftUI `.global` is top-left — flip against the content
    /// view's height, exactly as the swipe / drag monitors flip their event
    /// points (`content.bounds.height - locationInWindow.y`).
    public var rect: CGRect {
        guard let anchor, let window = anchor.window else { return .zero }
        let w = anchor.convert(anchor.bounds, to: nil) // window base coords (bottom-left)
        let h = window.contentView?.bounds.height ?? window.frame.height
        return CGRect(x: w.minX, y: h - w.maxY, width: w.width, height: w.height)
    }
    #else
    weak var anchor: UIView?
    public var rect: CGRect {
        guard let anchor, anchor.window != nil else { return .zero }
        return anchor.convert(anchor.bounds, to: nil) // window coords == SwiftUI .global (top-left)
    }
    #endif

    public init() {}
}

public extension View {
    /// Keep `holder.rect` answerable with this view's window frame, computed
    /// lazily at read time via a passive backing view — no `onChange(of: CGRect)`
    /// layout churn (see LiveFrame).
    func trackingFrame(into holder: LiveFrame) -> some View {
        background(FrameAnchor(holder: holder))
    }
}

// The passive anchor: fills the tracked view (as its background), never draws,
// never participates in hit-testing — exists only so LiveFrame can convert its
// bounds to window coordinates on demand.
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
private struct FrameAnchor: NSViewRepresentable {
    let holder: LiveFrame

    func makeNSView(context: Context) -> NSView {
        let v = PassiveView()
        holder.anchor = v
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        holder.anchor = v
    }

    // Transparent to clicks so the tracked content (and anything beneath it)
    // keeps its taps — the same idiom as AnimatedGIFView's backing view.
    private final class PassiveView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#else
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
