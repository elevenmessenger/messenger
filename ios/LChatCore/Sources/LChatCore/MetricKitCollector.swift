import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

// 🤖 MetricKit intake: the OS's own APM. Payloads arrive about once a day
// (metrics: launch-time histograms, hang totals, memory peaks; diagnostics:
// hang call trees — the gold for chasing "little cuts" on devices nobody is
// profiling). Each arrival is filed verbatim as JSON under
// Library/Logs/perf-diagnostics/ plus one compact ledger line, so the
// Settings report carries both the summary and the raw material. Started and
// stopped by Perf.setRecording — no consent, no collection.
#if canImport(MetricKit)
final class MetricKitCollector: NSObject, MXMetricManagerSubscriber {
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func stop() {
        guard started else { return }
        started = false
        MXMetricManager.shared.remove(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for p in payloads {
            file(json: p.jsonRepresentation(), prefix: "metrics")
            Perf.record(kind: "metric", name: "metrickit.daily", ms: nil, detail: summarize(p))
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            file(json: p.jsonRepresentation(), prefix: "diagnostics")
            let hangs = p.hangDiagnostics ?? []
            guard !hangs.isEmpty else { continue }
            let total = hangs.reduce(0.0) {
                $0 + $1.hangDuration.converted(to: .milliseconds).value
            }
            Perf.record(kind: "diag", name: "metrickit.hangs", ms: total,
                        detail: "\(hangs.count) \(hangs.count == 1 ? "hang" : "hangs") with call trees")
        }
    }

    /// "launch avg 812ms · hang 3.2s/day" — enough for the ledger to show
    /// trend; the filed payload holds the full histograms.
    private func summarize(_ p: MXMetricPayload) -> String {
        var parts: [String] = []
        if let avg = Self.histogramAverageMs(p.applicationLaunchMetrics?.histogrammedTimeToFirstDraw) {
            parts.append("launch avg \(Int(avg))ms")
        }
        if let hang = Self.histogramTotalMs(p.applicationResponsivenessMetrics?.histogrammedApplicationHangTime) {
            parts.append("hang total \((hang / 1000).formatted(.number.precision(.fractionLength(1))))s")
        }
        return parts.isEmpty ? "payload filed" : parts.joined(separator: " · ")
    }

    // MXHistogram walks: buckets carry (start, end, count); average uses the
    // bucket midpoint, total sums midpoint×count — the standard reduction.
    private static func histogramAverageMs(_ h: MXHistogram<UnitDuration>?) -> Double? {
        var weighted = 0.0, count = 0.0
        forEachBucket(h) { midMs, n in
            weighted += midMs * n
            count += n
        }
        return count > 0 ? weighted / count : nil
    }

    private static func histogramTotalMs(_ h: MXHistogram<UnitDuration>?) -> Double? {
        var total = 0.0, any = false
        forEachBucket(h) { midMs, n in
            total += midMs * n
            any = true
        }
        return any ? total : nil
    }

    private static func forEachBucket(_ h: MXHistogram<UnitDuration>?,
                                      _ body: (_ midMs: Double, _ count: Double) -> Void) {
        guard let h else { return }
        let e = h.bucketEnumerator
        while let b = e.nextObject() as? MXHistogramBucket<UnitDuration> {
            let mid = (b.bucketStart.converted(to: .milliseconds).value
                       + b.bucketEnd.converted(to: .milliseconds).value) / 2
            body(mid, Double(b.bucketCount))
        }
    }

    /// One file per arrival, ISO-stamped so a directory sort is
    /// chronological; keep the newest 24 (a few weeks of dailies). The stamp
    /// alone isn't unique — a batch (first subscribe delivers the accumulated
    /// backlog in one call) lands within a second — so a random suffix keeps
    /// same-second payloads from overwriting each other.
    private func file(json: Data, prefix: String) {
        guard Perf.isRecording else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let unique = UUID().uuidString.prefix(8)
        let url = Perf.diagnosticsDir.appendingPathComponent("\(stamp)-\(prefix)-\(unique).json")
        try? json.write(to: url, options: .atomic)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: Perf.diagnosticsDir.path),
              names.count > 24 else { return }
        for name in names.sorted().dropLast(24) {
            try? fm.removeItem(at: Perf.diagnosticsDir.appendingPathComponent(name))
        }
    }
}
#else
final class MetricKitCollector: NSObject {
    func start() {}
    func stop() {}
}
#endif
