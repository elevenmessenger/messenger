import AppKit
import XCTest

// 🤖 For tests that meet a Mac screen the way a person does: what VoiceOver
// finds in `window`, pressing it, and a picture (`SHOTS` set, as by
// `./tools/dev test locked mac`).
@MainActor
class MacScreenTestCase: XCTestCase {
    var window: NSWindow!

    func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Something VoiceOver would find. Asked for the way VoiceOver asks, through
    /// the AX interface: SwiftUI builds no tree for accessibilityChildren(). A
    /// process may always ask about itself.
    struct Item {
        let element: AXUIElement, role: String, words: String
        var presses: Bool { [kAXButtonRole, "AXLink", kAXCheckBoxRole].contains(role) }
    }

    /// Everything on the window, or on its sheet when one is up.
    func items() -> [Item] {
        func read(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        func children(_ e: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
            read(e, name) as? [AXUIElement] ?? []
        }
        func role(_ e: AXUIElement) -> String { read(e, kAXRoleAttribute) as? String ?? "" }
        var out: [Item] = []
        func walk(_ e: AXUIElement) {
            var words = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { read(e, $0) as? String }
            // A switch is named by the words beside it.
            if role(e) == kAXCheckBoxRole, let beside = read(e, kAXTitleUIElementAttribute) { words.insert(read(beside as! AXUIElement, kAXValueAttribute) as? String ?? "", at: 0) }
            out.append(Item(element: e, role: role(e), words: words.filter { !$0.isEmpty }.joined(separator: " ")))
            children(e).forEach(walk)
        }
        let app = AXUIElementCreateApplication(getpid())
        // A window with a subtitle has both in its title here.
        let title = { (e: AXUIElement) in read(e, kAXTitleAttribute) as? String ?? "" }
        guard let ours = children(app, kAXWindowsAttribute).first(where: { title($0) == window.title || (!window.subtitle.isEmpty && title($0).hasPrefix(window.title) && title($0).hasSuffix(window.subtitle)) })
        else { return [] }
        walk(children(ours).first { role($0) == kAXSheetRole } ?? ours)
        return out
    }

    @discardableResult
    func see(_ text: String, line: UInt = #line) async -> Bool {
        var last: [Item] = []
        for _ in 0..<60 {
            last = items()
            if last.contains(where: { $0.words.contains(text) }) { return true }
            await pause(0.1)
        }
        XCTFail("never saw “\(text)”: \(last.map(\.words).filter { !$0.isEmpty })", line: line)
        return false
    }
    func press(_ label: String, line: UInt = #line) async {
        guard await see(label, line: line) else { return }
        guard let b = items().first(where: { $0.presses && $0.words.hasPrefix(label) }) else {
            return XCTFail("no button “\(label)”", line: line)
        }
        let said = AXUIElementPerformAction(b.element, kAXPressAction as CFString)
        await pause(0.6) // a sheet's slide
        // A button that takes its own sheet away can answer with an error.
        if said != .success, items().contains(where: { CFEqual($0.element, b.element) }) {
            XCTFail("“\(label)” didn't press: \(said.rawValue)", line: line)
        }
    }

    /// What's on the window, or on its sheet when one is up; whole with its title.
    func picture(_ name: String, whole: Bool = false, line: UInt = #line) {
        let content = (window.attachedSheet ?? window).contentView
        guard ProcessInfo.processInfo.environment["SHOTS"] != nil, let view = whole ? content?.superview ?? content : content,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // A sheet draws no background of its own, so put the window's under it.
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill(using: .destinationOver)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        // The host is sandboxed and its folder is its own, so the picture goes out
        // as lines of output for tools/dev to join and save: short ones, so the
        // app's own logging can't land in the middle of one.
        guard let png = rep.representation(using: .png, properties: [:]) else { return XCTFail("no picture of \(name)", line: line) }
        let text = Array(png.base64EncodedString())
        for at in stride(from: 0, to: text.count, by: 4000) {
            print("\nSHOT mac-\(name).png \(String(text[at..<min(at + 4000, text.count)]))")
            fflush(stdout)
        }
    }

    /// A key press for the sheet that's up.
    func keyDown(_ c: String, _ code: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.attachedSheet?.windowNumber ?? 0,
                         context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!
    }
}
