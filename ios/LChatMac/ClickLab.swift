import AppKit

// 🤖 ClickLab — the click-eating diagnostic rig behind the two dead-composer
// fixes (#930 focus-stealing, #1023 FrostedBand hitTest), made a permanent
// resident. The bug class is intermittent and not SwiftUI-debuggable (SwiftUI
// does not keep representable NSViews' z-order in step with its own stack, and
// NSView.hitTest walks NSView order), so a repro is only worth anything if the
// build that shows it can say who actually received the click. Debug builds
// log every left mouse-down's AppKit hit-test chain plus a first-responder
// timeline; Release builds compile the whole rig out.
//
// Log: <container>/Library/Logs/ClickLab.log (the app is sandboxed, so from
// the outside that's ~/Library/Containers/<bundle id>/Data/Library/Logs/).
// A launch rotates the previous session's log to ClickLab.prev.log.
// Opt out with `defaults write <bundle id> clickLab -bool NO`.
enum ClickLab {
#if DEBUG
    private static var mouseMonitor: Any?
    private static var pollTimer: Timer?
    private static var lastResponder = ""
    private static var handle: FileHandle?

    private static let logURL: URL = {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("ClickLab.log")
    }()

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func start() {
        if UserDefaults.standard.object(forKey: "clickLab") != nil,
           !UserDefaults.standard.bool(forKey: "clickLab") { return }
        // Keep exactly one previous session — the interesting window is always
        // "the run where it just happened", and unbounded append only grows.
        let prev = logURL.deletingPathExtension().appendingPathExtension("prev.log")
        try? FileManager.default.removeItem(at: prev)
        try? FileManager.default.moveItem(at: logURL, to: prev)

        let info = Bundle.main.infoDictionary
        let ver = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        log("=== ClickLab start — \(Bundle.main.bundleIdentifier ?? "?") \(ver)")

        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            logMouseDown(event)
            return event
        }
        // The caret ping-pong in #1023 played out over ~a second (click resigns
        // to the window, the focus binding re-grabs a beat later) — a 0.25s
        // change-only timeline is fine-grained enough to show that dance.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            pollFirstResponder()
        }
        RunLoop.main.add(pollTimer!, forMode: .common)
    }

    private static func logMouseDown(_ event: NSEvent) {
        guard let window = event.window, let root = window.contentView else {
            log("mouseDown w#\(event.windowNumber) — no contentView")
            return
        }
        // hitTest takes the point in the receiver's SUPERVIEW's coordinates
        // (the theme frame, for a window's contentView).
        let p = (root.superview ?? root).convert(event.locationInWindow, from: nil)
        let hit = root.hitTest(p)
        var chain: [String] = []
        var v: NSView? = hit
        while let cur = v, chain.count < 10 {
            chain.append(String(describing: type(of: cur)))
            if cur === root { break }
            v = cur.superview
        }
        let at = "(\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y)))"
        if let hit {
            let eater = hit is NSVisualEffectView ? "  ⚠️ decorative view took the click" : ""
            log("mouseDown \(at) w#\(window.windowNumber) → \(chain.joined(separator: " < "))\(eater)")
        } else {
            log("mouseDown \(at) w#\(window.windowNumber) → hitTest nil (falls to the window)")
        }
    }

    private static func pollFirstResponder() {
        let window = NSApp.keyWindow
        let fr = window?.firstResponder
        let desc: String
        if let fr {
            let ptr = UInt(bitPattern: ObjectIdentifier(fr).hashValue) & 0xFFFF
            desc = "\(type(of: fr))#\(String(ptr, radix: 16)) w#\(window?.windowNumber ?? -1)"
        } else {
            desc = window == nil ? "no key window" : "nil"
        }
        guard desc != lastResponder else { return }
        log("responder: \(lastResponder.isEmpty ? "—" : lastResponder) → \(desc)")
        lastResponder = desc
    }

    private static func log(_ line: String) {
        NSLog("[ClickLab] %@", line)
        let data = Data("\(timeFmt.string(from: Date())) \(line)\n".utf8)
        if handle == nil {
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: logURL)
            _ = try? handle?.seekToEnd()
        }
        try? handle?.write(contentsOf: data)
    }
#else
    static func start() {}
#endif
}
