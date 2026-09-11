#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI

/// A transparent avatar button that measures the actual clicked AppKit view.
/// No shared frame holder or continuous geometry observation is needed.
struct AvatarClickTarget: NSViewRepresentable {
    let label: String
    let onTap: (CGRect) -> Void

    func makeNSView(context: Context) -> Button {
        let button = Button(frame: .zero)
        button.title = ""
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.target = button
        button.action = #selector(Button.clicked)
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.onTap = onTap
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    final class Button: NSButton {
        var onTap: ((CGRect) -> Void)?

        // The SwiftUI image underneath provides all the visible content.
        override func draw(_ dirtyRect: NSRect) {}

        @objc func clicked() {
            guard let content = window?.contentView else { return }
            let rect = convert(bounds, to: content)
            let top = content.isFlipped ? rect.minY : content.bounds.maxY - rect.maxY
            onTap?(CGRect(x: rect.minX, y: top, width: rect.width, height: rect.height))
        }
    }
}
#endif
