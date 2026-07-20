import Foundation

// 🤖 The main-thread hang watchdog — ClickLab's stall ticker (LChatMac),
// generalised so both apps report hangs into the perf ledger. A background
// timer pings the main queue every 200ms; any ping serviced late means main
// was wedged, and the lag ≈ how long. Cheap enough to run for a whole
// session: one async block per 200ms, no stack sampling (MetricKit's hang
// diagnostics carry the call trees; this catches the sub-hang stutters
// that MetricKit's threshold ignores but fingers feel). The 250ms floor is
// Apple's own responsiveness bar — the first field day showed felt hangs
// living below the original 400ms floor, invisible; HitchRecorder covers
// the band below this.
final class HangWatchdog {
    private var ticker: DispatchSourceTimer?
    // A long hang queues several pings that all drain in one burst; the first
    // serviced carries the full lag, the rest shrink toward zero. Report the
    // first, swallow the burst. Main-thread state (pings land on main).
    private var suppressUntil = DispatchTime.now()

    func start() {
        guard ticker == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "lchat.perf.watchdog"))
        t.schedule(deadline: .now() + 1, repeating: .milliseconds(200))
        t.setEventHandler {
            let sent = DispatchTime.now()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let now = DispatchTime.now()
                let lagMs = Double(now.uptimeNanoseconds &- sent.uptimeNanoseconds) / 1e6
                guard lagMs > 250, now > self.suppressUntil else { return }
                self.suppressUntil = now + .seconds(1)
                Perf.recordHang(ms: lagMs)
            }
        }
        t.resume()
        ticker = t
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
    }
}
