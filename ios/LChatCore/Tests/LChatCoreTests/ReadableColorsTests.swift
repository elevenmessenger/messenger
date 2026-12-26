import SwiftUI
import XCTest
@testable import LChatCore

// 🤖 The locked and approval screens' text at 4.5 to 1 (WCAG 2.2 AA), in the
// light and the dark, on whatever they put it on.
@MainActor
final class ReadableColorsTests: XCTestCase {
    private typealias Shade = ReadableColor.Shade

    private func shade(_ color: Color, dark: Bool) -> Shade {
        var env = EnvironmentValues()
        env.colorScheme = dark ? .dark : .light
        let c = color.resolve(in: env)
        return Shade(Double(c.red), Double(c.green), Double(c.blue), Double(c.opacity))
    }
    /// The pages these screens are drawn on: white; black, the Mac's window, an iPhone's sheet.
    private func pages(dark: Bool) -> [Shade] {
        dark ? [.black, Shade(30 / 255, 30 / 255, 30 / 255), Shade(28 / 255, 28 / 255, 30 / 255)] : [.white]
    }

    func testTheSums() {
        XCTAssertEqual(Shade.black.contrast(on: .white), 21, accuracy: 0.01)
        XCTAssertEqual(Shade(0, 0, 0, 0.498).contrast(on: .white), 3.95, accuracy: 0.05, "the Mac's own grey")
        XCTAssertEqual(Shade(0.357, 0.424, 1).contrast(on: .white), 4.17, accuracy: 0.02, "the iPhone's accent")
    }

    func testEveryTextReads() {
        for dark in [false, true] {
            let button = dark ? ReadableColor.darkButton : ReadableColor.lightButton
            for page in pages(dark: dark) {
                XCTAssertGreaterThanOrEqual(shade(ReadableColor.secondary, dark: dark).contrast(on: page), 4.5, "grey, dark \(dark)")
                XCTAssertGreaterThanOrEqual(shade(ReadableColor.accentText, dark: dark).contrast(on: page), 4.5, "link, dark \(dark)")
                XCTAssertGreaterThanOrEqual(shade(ReadableColor.danger, dark: dark).contrast(on: page), 4.5, "red, dark \(dark)")
            }
            XCTAssertGreaterThanOrEqual(shade(ReadableColor.accentText, dark: dark).contrast(on: button), 4.5, "button, dark \(dark)")
            XCTAssertGreaterThanOrEqual(Shade.white.contrast(on: shade(ReadableColor.accentFill, dark: dark)), 4.5, "Allow, dark \(dark)")
        }
    }

    /// A Mac's accent is the person's own choice, and yellow is one.
    func testAnyAccentReads() {
        for accent in [Shade(1, 0.8, 0), Shade(1, 0.58, 0), Shade(0.2, 0.78, 0.35), Shade(1, 0.18, 0.33), Shade(0.56, 0.56, 0.58)] {
            XCTAssertGreaterThanOrEqual(accent.toward(.black, until: 4.6, against: ReadableColor.lightButton).contrast(on: ReadableColor.lightButton), 4.5)
            XCTAssertGreaterThanOrEqual(accent.toward(.white, until: 4.6, against: ReadableColor.darkButton).contrast(on: ReadableColor.darkButton), 4.5)
        }
        let already = Shade(0, 0, 0.5)
        XCTAssertEqual(already.toward(.black, until: 4.6, against: .white), already, "left alone when it already reads")
    }
}
