import SwiftUI
import UIKit

// 🤖 Reaches the UIScrollView underneath a SwiftUI ScrollView to set UIKit-only
// behaviour (keyboardDismissMode = .interactive: the keyboard tracks the finger
// AND the list keeps scrolling — SwiftUI's .scrollDismissesKeyboard(.interactively)
// freezes the scroll while the keyboard moves). The probe sits in the content;
// its superview chain passes through the scroll view.
struct ScrollViewIntrospect: UIViewRepresentable {
    let configure: (UIScrollView) -> Void

    func makeUIView(context: Context) -> UIView {
        let probe = UIView()
        probe.isUserInteractionEnabled = false
        DispatchQueue.main.async { apply(from: probe) }
        return probe
    }

    func updateUIView(_ probe: UIView, context: Context) {
        DispatchQueue.main.async { apply(from: probe) }
    }

    private func apply(from probe: UIView) {
        // Up first (probe inside the scroll content), then down from the top —
        // covers both content and background placements.
        var view: UIView? = probe.superview
        var top: UIView = probe
        while let v = view {
            if let scroll = v as? UIScrollView {
                configure(scroll)
                return
            }
            top = v
            view = v.superview
        }
        if let scroll = Self.descendantScrollView(of: top) { configure(scroll) }
    }

    private static func descendantScrollView(of view: UIView) -> UIScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? UIScrollView { return scroll }
            if let found = descendantScrollView(of: sub) { return found }
        }
        return nil
    }
}
