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
    private static var observers: [NSObjectProtocol] = []
    private static var watchdog: DispatchSourceTimer?
    private static var lastResponder = ""
    private static var handle: FileHandle?

    private static let logURL: URL = {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("ClickLab.log")
    }()

    // The heartbeat: rewritten from the MAIN thread every ~1s, so an outside
    // watcher can `sample` the process while a wedge is still in progress
    // (the in-log watchdog only reports a stall after it drains — too late
    // to capture the blocked stack).
    private static let beatURL = logURL.deletingLastPathComponent()
        .appendingPathComponent("ClickLab.heartbeat")
    private static var beatCounter = 0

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

        // The activation timeline — "dead right after loading into the
        // window" implicates the focus gauntlet (app-activate → pullHome,
        // window-key → the composer focus binding re-asserts), so stamp
        // every transition the dead spell can be correlated against.
        let nc = NotificationCenter.default
        let acts: [(Notification.Name, String)] = [
            (NSApplication.didBecomeActiveNotification, "app ACTIVE"),
            (NSApplication.didResignActiveNotification, "app inactive"),
            (NSWindow.didBecomeKeyNotification, "window KEY"),
            (NSWindow.didResignKeyNotification, "window unkey"),
        ]
        for (name, label) in acts {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { note in
                let w = (note.object as? NSWindow).map { " w#\($0.windowNumber)" } ?? ""
                log("\(label)\(w)")
            })
        }

        // The stall watchdog — distinguishes "clicks are being eaten" (main
        // thread fine, hit-test chain wrong) from "the app is hung" (main
        // thread blocked, nothing responds). A background ticker pings main
        // every 200ms; any ping serviced >400ms late is a stall, and the
        // printed lag ≈ how long main was wedged.
        let ticker = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "clicklab.watchdog"))
        ticker.schedule(deadline: .now() + 1, repeating: .milliseconds(200))
        ticker.setEventHandler {
            let sent = Date()
            DispatchQueue.main.async {
                let lag = -sent.timeIntervalSinceNow
                if lag > 0.4 { log(String(format: "⏳ main-thread stall: ping serviced %.2fs late", lag)) }
            }
        }
        ticker.resume()
        watchdog = ticker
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
        let notKey = window.isKeyWindow ? "" : " [window NOT key]"
        if let hit {
            let eater = hit is NSVisualEffectView ? "  ⚠️ decorative view took the click" : ""
            log("mouseDown \(at) w#\(window.windowNumber)\(notKey) → \(chain.joined(separator: " < "))\(eater)")
        } else {
            log("mouseDown \(at) w#\(window.windowNumber)\(notKey) → hitTest nil (falls to the window)")
        }
        composerAudit(in: root, click: event.locationInWindow, hit: hit)
    }

    // Capture 1 (2026-07-17 10:14) showed clicks in the composer region
    // reaching only NSHostingView — the field's host absent from hit-testing
    // entirely. This audit answers "where WAS the composer then": for every
    // mounted ComposerTextView, was it visible, where was its clickable
    // frame, and did a click inside that frame nonetheless miss it.
    private static func composerAudit(in root: NSView, click: NSPoint, hit: NSView?) {
        var composers: [ComposerTextView] = []
        func walk(_ v: NSView) {
            if let c = v as? ComposerTextView { composers.append(c) }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        var visible = 0
        for c in composers {
            guard let scroll = c.enclosingScrollView else { continue }
            let shown = !scroll.isHiddenOrHasHiddenAncestor && scroll.alphaValue > 0.05
            if shown { visible += 1 }
            let f = scroll.convert(scroll.bounds, to: nil)
            if f.contains(click), !(hit?.isDescendant(of: scroll) ?? false) {
                log(String(format: "⚠️ click inside a composer frame (%.0f,%.0f %.0f×%.0f shown=%@ alpha=%.2f) but the hit chain missed it",
                           f.origin.x, f.origin.y, f.width, f.height, shown ? "yes" : "NO", scroll.alphaValue))
            }
        }
        if visible != 1 {
            log("composer census: \(composers.count) mounted, \(visible) visible")
        }
    }

    private static func pollFirstResponder() {
        beatCounter += 1
        if beatCounter % 4 == 0 { try? Data("♥".utf8).write(to: beatURL) }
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
