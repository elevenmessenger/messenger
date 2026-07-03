import SwiftUI
import UIKit

// iOS 26 pops navigation on a rightward swipe from anywhere in the view, which
// fights the feed's swipe-to-reply (a web gesture inside the WKWebView). Turn
// the content-pop gesture off so going back is the classic left-screen-edge
// swipe only. Installed from ChatView; the edge gesture stays untouched.
struct EdgeOnlyBackGesture: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Probe: UIView {
        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let nav = navigationController() else { return }
            #if os(iOS)
            if #available(iOS 26.0, *) {
                nav.interactiveContentPopGestureRecognizer?.isEnabled = false
            }
            #endif
        }

        private func navigationController() -> UINavigationController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let vc = current as? UIViewController {
                    if let nav = vc as? UINavigationController { return nav }
                    if let nav = vc.navigationController { return nav }
                }
                responder = current.next
            }
            return nil
        }
    }
}
