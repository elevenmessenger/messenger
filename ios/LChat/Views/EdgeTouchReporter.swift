import SwiftUI
import UIKit

// Reports, via `onChange`, whether a finger is currently pressing in the left
// screen-edge zone — the strip where a drawer-open drag begins — from the moment
// it lands until it lifts. RootView freezes the chat list's scroll on this, so an
// edge pull slides the drawer in without the list scrolling out from under it.
//
// Why UIKit and not a SwiftUI `DragGesture(minimumDistance: 0)`: that gesture
// recognises on touch-down and, even as a `.simultaneousGesture`, swallows the
// list rows' taps. A `UILongPressGestureRecognizer` with `cancelsTouchesInView =
// false` observes the touch-down without stealing it — we only need to *know* a
// touch began at the edge, not consume it, so taps and scrolling stay intact.
struct EdgeTouchReporter: UIViewRepresentable {
    var edgeWidth: CGFloat = 44
    var onChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(edgeWidth: edgeWidth, onChange: onChange) }

    func makeUIView(context: Context) -> UIView { Probe(coordinator: context.coordinator) }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.edgeWidth = edgeWidth
        context.coordinator.onChange = onChange
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var edgeWidth: CGFloat
        var onChange: (Bool) -> Void

        init(edgeWidth: CGFloat, onChange: @escaping (Bool) -> Void) {
            self.edgeWidth = edgeWidth
            self.onChange = onChange
        }

        @objc func handle(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began:
                onChange(g.location(in: g.view).x < edgeWidth)
            case .ended, .cancelled, .failed:
                onChange(false)
            default:
                break
            }
        }

        // Coexist with everything — the scroll view, the drawer drag, row taps.
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    // A zero-size, non-interactive probe that hangs the recognizer on its
    // superview — an ancestor of the list — so the recognizer sees the list's
    // touches while the probe itself never appears in hit-testing.
    final class Probe: UIView {
        private let recognizer: UILongPressGestureRecognizer
        private weak var host: UIView?

        init(coordinator: Coordinator) {
            recognizer = UILongPressGestureRecognizer(target: coordinator,
                                                      action: #selector(Coordinator.handle(_:)))
            // Fire at touch-down, and don't bail when the finger then moves off to
            // become a drag — we want the whole press, down to up.
            recognizer.minimumPressDuration = 0
            recognizer.allowableMovement = .greatestFiniteMagnitude
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            super.init(frame: .zero)
            recognizer.delegate = coordinator
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let host = superview, recognizer.view !== host else { return }
            recognizer.view?.removeGestureRecognizer(recognizer)
            host.addGestureRecognizer(recognizer)
            self.host = host
        }

        override func removeFromSuperview() {
            host?.removeGestureRecognizer(recognizer)
            host = nil
            super.removeFromSuperview()
        }
    }
}
