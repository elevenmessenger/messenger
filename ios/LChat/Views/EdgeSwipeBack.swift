import SwiftUI
import UIKit

// A left-screen-edge swipe that runs `action` (used to go back to the chat list).
// Installed as a UIScreenEdgePanGestureRecognizer on the window so it coexists
// with the scroll view and the message swipe-to-reply instead of fighting them.
struct EdgeSwipeBack: UIViewRepresentable {
    var action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action) }
    func makeUIView(context: Context) -> UIView { ProbeView(context.coordinator) }
    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.action = action }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }

        @objc func handle(_ g: UIScreenEdgePanGestureRecognizer) {
            if g.state == .ended || g.state == .recognized { action() }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }

    // Adds the recognizer when it joins a window and removes it when it leaves, so
    // it doesn't linger after the chat view goes away.
    final class ProbeView: UIView {
        private let coordinator: Coordinator
        private weak var recognizer: UIScreenEdgePanGestureRecognizer?

        init(_ coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window, recognizer == nil {
                let g = UIScreenEdgePanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handle))
                g.edges = .left
                g.delegate = coordinator
                window.addGestureRecognizer(g)
                recognizer = g
            } else if window == nil, let g = recognizer {
                g.view?.removeGestureRecognizer(g)
                recognizer = nil
            }
        }
    }
}
