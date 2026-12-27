import LChatCore
import SwiftUI
import UIKit
import XCTest

/// 🤖 `.readableColors()` makes its accent the tint, and UIKit can answer "what
/// is the accent?" with the tint. If `ReadableColor` asked that way it would be
/// asking itself, until the stack ran out and the app closed.
@MainActor
final class ReadableColorTests: XCTestCase {
    func testTheAccentIsNotReadFromTheTintItSets() {
        let tint = UIColor(ReadableColor.accentText)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
            window.overrideUserInterfaceStyle = style
            window.tintColor = tint
            let button = UIButton(configuration: .plain())
            button.configuration?.image = UIImage(systemName: "chevron.backward")
            button.frame = window.bounds
            window.addSubview(button)
            window.isHidden = false
            window.layoutIfNeeded()
            // Reading it at all is the test: this is where the app closed.
            var alpha: CGFloat = 0
            button.tintColor.resolvedColor(with: button.traitCollection).getRed(nil, green: nil, blue: nil, alpha: &alpha)
            XCTAssertEqual(alpha, 1)
            window.isHidden = true
        }
    }
}
