import Foundation
#if os(iOS) && canImport(UIKit)
import UIKit

// 🤖 Frame-hitch capture (iOS): the layer between "smooth" and a watchdog
// hang. The first day of field data showed hangs people FEEL that never
// trip the 250ms watchdog — scroll-storm frame drops in the 100–250ms band
// (the same class HitchLogger was built to chase). A display link ticks
// once per rendered frame; a gap ≥120ms is a properly dropped bunch of
// frames and records as a "hitch" ledger event. Started/stopped with
// recording (Perf.setRecording), so Release builds without consent never
// run the link. Mac has no CADisplayLink — the watchdog covers it there
// (deliberately iOS-only).
final class HitchRecorder {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
        // The link pauses in the background; the first tick after resume
        // spans the whole suspension and would read as a monster hitch.
        // Reset the baseline on every foreground transition instead.
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in self?.last = 0 })
    }

    func stop() {
        link?.invalidate()
        link = nil
        last = 0
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    @objc private func tick(_ l: CADisplayLink) {
        defer { last = l.timestamp }
        guard last > 0 else { return }
        let gapMs = (l.timestamp - last) * 1000
        // >5s can only be a suspension the notification didn't cover
        // (scene detach, system UI) — never a real render gap.
        guard gapMs >= 120, gapMs < 5000 else { return }
        Perf.recordHitch(ms: gapMs)
    }
}
#else
final class HitchRecorder {
    func start() {}
    func stop() {}
}
#endif
