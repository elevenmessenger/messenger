// 🤖 mac-feed-probe — the off-screen SwiftUI geometry instrument behind the
// Mac feed's scroll-pin rules (ios/LChatMac/NativeFeedView.swift,
// ios/LChatCore/Sources/LChatCore/FeedGeometry.swift). A stand-alone
// ScrollView + LazyVStack shaped like the transcript (bottom safeAreaInset
// for the composer band, bottom sentinel, defaultScrollAnchor(.bottom)),
// mounted in an NSWindow at -12000,-12000 under a prohibited activation
// policy — it never touches the screen — that appends rows, pins, and logs
// what SwiftUI actually did with the frames. Every "measured off-screen"
// note in those files came from a run of this.
//
//   swiftc -O -o /tmp/feed-probe tools/mac-feed-probe/probe.swift
//   PROBE_MODE=<mode> /tmp/feed-probe
//
// Modes (the recovery tried when the appended row lands below the fold):
//   offscreen | orderout | onscreen   short rows; window off-screen /
//                                     ordered out / on-screen-invisible
//   tall            a 400pt row + the heavy loop's jolt to the top
//   tall-nojolt     … and no recovery (stays 165pt short — the stale size)
//   tall-row        … scrollTo(lastRow, .bottom)      (no-op)
//   tall-top        … scrollTo(sentinel, .top)        (no-op)
//   tall-up         … a small upward scroll           (relayouts, re-pins stale)
//   tall-anim       … withAnimation scrollTo(sentinel) (no-op)
//   tall-nudge      … a sub-point padding change      (lands flush — the fix)
//
// Prefer `./tools/dev test macfeed` for the REAL view; reach for this when
// the question is "what does SwiftUI do", not "what does our code do".

import SwiftUI
import AppKit

// Off-screen probe: does a NOT-visible window (off-screen / ordered out) still
// lay out appended rows + honour scrollTo, so a pin verify can pass?
enum Log { static var lines: [String] = []; static func add(_ s: String) { lines.append(s) } }

final class Frames: ObservableObject {
    var rows: [Int: CGRect] = [:]
    var viewport: CGSize = .zero
    var layoutPasses = 0
}

extension Notification.Name {
    static let probeAppend = Notification.Name("probe.append")
    static let probePin = Notification.Name("probe.pin")
    static let probeJolt = Notification.Name("probe.jolt")
    static let probeRow = Notification.Name("probe.row")
    static let probeTop = Notification.Name("probe.top")
    static let probeUp = Notification.Name("probe.up")
    static let probeNudge = Notification.Name("probe.nudge")
    static let probeAnim = Notification.Name("probe.anim")
}

var tallAppend = false
struct Feed: View {
    @ObservedObject var frames: Frames
    @State var rows: [Int] = Array(0..<60)
    @State var nudge = false
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(rows, id: \.self) { i in
                        Text("row \(i)")
                            .frame(maxWidth: .infinity)
                            .frame(height: i >= 60 && tallAppend ? 400 : (i % 3 == 0 ? 80 : 30))
                            .background(GeometryReader { g in
                                let _ = { frames.rows[i] = g.frame(in: .named("feed")); frames.layoutPasses += 1 }()
                                Color.clear.onDisappear { frames.rows.removeValue(forKey: i) }
                            })
                            .id(i)
                    }
                    Color.clear.frame(height: 1).id(-1)
                }
                .padding(.vertical, 6)
                .padding(.bottom, nudge ? 0.01 : 0)
                .frame(minHeight: 432, alignment: .top)
            }
            .coordinateSpace(name: "feed")
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { frames.viewport = g.size }
                    .onChange(of: g.size) { _, s in frames.viewport = s }
            })
            .defaultScrollAnchor(.bottom)
            .safeAreaInset(edge: .bottom) { Color.gray.frame(height: 60) }
            .onReceive(NotificationCenter.default.publisher(for: .probeAppend)) { n in
                let n0 = rows.count
                rows.append(contentsOf: [n0, n0 + 1, n0 + 2])
                proxy.scrollTo(-1, anchor: .bottom)
            }
            .onReceive(NotificationCenter.default.publisher(for: .probeRow)) { _ in
                proxy.scrollTo(rows.last!, anchor: .bottom)
            }
            .onReceive(NotificationCenter.default.publisher(for: .probeTop)) { _ in
                proxy.scrollTo(-1, anchor: .top)
            }
            .onReceive(NotificationCenter.default.publisher(for: .probeUp)) { _ in
                // the materialised row straddling the viewport's top edge
                if let r = frames.rows.filter({ $0.value.minY < 0 }).max(by: { $0.value.minY < $1.value.minY }) {
                    Log.add("  up-jolt target row \(r.key) minY=\(Int(r.value.minY))")
                    proxy.scrollTo(r.key, anchor: .top)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .probeNudge)) { _ in nudge.toggle() }
            .onReceive(NotificationCenter.default.publisher(for: .probeAnim)) { _ in
                withAnimation { proxy.scrollTo(-1, anchor: .bottom) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .probeJolt)) { _ in
                proxy.scrollTo(0, anchor: .top)
            }
            .onReceive(NotificationCenter.default.publisher(for: .probePin)) { _ in
                proxy.scrollTo(-1, anchor: .bottom)
            }
        }
    }
}

let mode = ProcessInfo.processInfo.environment["PROBE_MODE"] ?? "offscreen"
tallAppend = mode.hasPrefix("tall")
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let frames = Frames()
let origin: NSPoint = mode == "onscreen" ? NSPoint(x: 0, y: 0) : NSPoint(x: -12000, y: -12000)
let win = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 400, height: 500)),
                   styleMask: [.titled], backing: .buffered, defer: false)
if mode == "onscreen" { win.alphaValue = 0.01; win.ignoresMouseEvents = true; win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow))) }
win.contentView = NSHostingView(rootView: Feed(frames: frames))
win.orderFront(nil)

func findScroll(_ v: NSView) -> NSScrollView? {
    if let s = v as? NSScrollView { return s }
    for sub in v.subviews { if let hit = findScroll(sub) { return hit } }
    return nil
}
func snapshot(_ label: String) {
    if let sv = findScroll(win.contentView!) {
        let off = sv.contentView.bounds.origin.y, docH = sv.documentView?.frame.height ?? -1
        Log.add("  NSScrollView \(type(of: sv)) offset=\(Int(off)) docH=\(Int(docH)) clipH=\(Int(sv.contentView.bounds.height)) max=\(Int(docH - sv.contentView.bounds.height)) insets=\(sv.contentInsets) autoInsets=\(sv.automaticallyAdjustsContentInsets) docVisible=\(sv.documentVisibleRect)")
    } else { Log.add("  no NSScrollView found") }
    let vis = win.occlusionState.contains(.visible)
    let ids = frames.rows.keys.sorted()
    let last = ids.last.flatMap { frames.rows[$0] }
    let flush = last.map { $0.maxY > frames.viewport.height * 0.5 && $0.maxY <= frames.viewport.height + 2 } ?? false
    Log.add("[\(mode)] \(label): visible=\(vis) viewport=\(frames.viewport.height) passes=\(frames.layoutPasses) rows=\(ids.first ?? -9)…\(ids.last ?? -9) (\(ids.count)) lastMaxY=\(last.map { String(format: "%.0f", $0.maxY) } ?? "nil") flush=\(flush)")
}

func at(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }

at(0.4) { snapshot("initial") }
if mode == "orderout" {
    at(0.45) { win.orderOut(nil); Log.add("[orderout] window ordered out") }
}
at(0.5) { NotificationCenter.default.post(name: .probeAppend, object: nil); Log.add("[\(mode)] appended 3 rows + scrollTo(bottom)") }
at(0.55) { snapshot("+50ms after append") }
at(0.8) { snapshot("+300ms after append") }
at(0.82) {
    let ids = frames.rows.keys.sorted(); let last = ids.last.flatMap { frames.rows[$0] }
    let flush = last.map { $0.maxY > frames.viewport.height * 0.5 && $0.maxY <= frames.viewport.height + 2 } ?? false
    if !flush {
        if mode.hasSuffix("row") { NotificationCenter.default.post(name: .probeRow, object: nil); Log.add("[\(mode)] NOT flush → scrollTo(lastRow, .bottom)") }
        else if mode.hasSuffix("top") { NotificationCenter.default.post(name: .probeTop, object: nil); Log.add("[\(mode)] NOT flush → scrollTo(sentinel, .top) overshoot") }
        else if mode.hasSuffix("nojolt") { Log.add("[\(mode)] NOT flush → nothing") }
        else if mode.hasSuffix("up") { NotificationCenter.default.post(name: .probeUp, object: nil); Log.add("[\(mode)] NOT flush → small upward scroll to the row straddling the top") }
        else if mode.hasSuffix("nudge") { NotificationCenter.default.post(name: .probeNudge, object: nil); Log.add("[\(mode)] NOT flush → 1pt layout nudge, no scroll") }
        else if mode.hasSuffix("anim") { NotificationCenter.default.post(name: .probeAnim, object: nil); Log.add("[\(mode)] NOT flush → withAnimation scrollTo(sentinel)") }
        else { NotificationCenter.default.post(name: .probeJolt, object: nil); Log.add("[\(mode)] NOT flush → heavy loop JOLTS to top of history") }
    }
}
at(0.87) { snapshot("+50ms after recovery") }
at(0.9) { NotificationCenter.default.post(name: .probePin, object: nil) }
at(0.95) { snapshot("+50ms after re-pin") }
at(1.3) { snapshot("+800ms") }
if mode == "orderout" {
    at(1.35) { win.orderFront(nil); Log.add("[orderout] window ordered front") }
    at(1.4) { snapshot("+50ms after orderFront") }
    at(1.7) { snapshot("+350ms after orderFront") }
}
at(2.0) { Log.lines.forEach { print($0) }; exit(0) }
RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
