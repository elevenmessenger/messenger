import Foundation
import os

// 🤖 Perf — the shared performance-instrumentation core for both native apps.
// Three layers, all local to the device:
//
//   1. os_signpost intervals around the seams that hurt (API calls, page
//      decrypt, thread-open, socket connects). Always on: signposts cost
//      nanoseconds, never leave the device, and make any build inspectable
//      in Instruments (os_signpost track, subsystem = bundle id).
//   2. A slow-event ledger: a span that overruns its budget, a main-thread
//      hang (HangWatchdog), or a noteworthy event (socket reconnect) appends
//      one JSON line to Library/Logs/perf-events.jsonl — so a device
//      accumulates its own "little cuts" record in the field, exportable
//      from Settings as a single report.
//   3. MetricKit daily payloads + hang diagnostics (MetricKitCollector),
//      filed beside the ledger.
//
// Recording (layers 2–3) is gated: Debug builds record by default; Release
// builds only when the Settings consent toggle is on. Nothing recorded ever
// includes message content, names, or keys — a span carries a fixed name, a
// duration, and at most a URL path or a row count. The apps call install()
// at launch; the extensions (NSE/share) never do, so for them this whole
// file is inert signpost emission.
public enum Perf {
    /// The consent/preference key ("perfDiagnostics"): unset means the build
    /// default below; the Settings toggle writes it on both platforms.
    public static let consentKey = "perfDiagnostics"

    /// Debug daily-drivers record without being asked; Release waits for the
    /// consent toggle — the deal Paul set for shipping APM at all.
    public static var defaultEnabled: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    public static var enabledPreference: Bool {
        (UserDefaults.standard.object(forKey: consentKey) as? Bool) ?? defaultEnabled
    }

    // MARK: - Lifecycle (apps only)

    private static let lock = NSLock()
    private static var installed = false
    private static var recording = false
    private static var installedAt = DispatchTime.now()
    private static var watchdog: HangWatchdog?
    private static var hitches: HitchRecorder?
    private static var metrics: MetricKitCollector?

    static var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return recording
    }

    /// Call once from each app's launch hook (never from an extension).
    public static func install() {
        lock.lock()
        let already = installed
        installed = true
        installedAt = .now()
        lock.unlock()
        guard !already else { return }
        setRecording(enabledPreference)
    }

    /// The Settings toggle's runtime half (the toggle itself persists the
    /// preference). Starts/stops the watchdog + MetricKit subscription and
    /// gates ledger writes; signposts stay on either way. Main thread only
    /// (install() and the Settings toggles) — watchdog/metrics are unlocked.
    public static func setRecording(_ on: Bool) {
        lock.lock()
        recording = on
        lock.unlock()
        if on {
            if watchdog == nil { watchdog = HangWatchdog() }
            watchdog?.start()
            if hitches == nil { hitches = HitchRecorder() }
            hitches?.start()
            if metrics == nil { metrics = MetricKitCollector() }
            metrics?.start()
        } else {
            watchdog?.stop()
            hitches?.stop()
            metrics?.stop()
        }
    }

    // MARK: - Signpost spans

    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.elevenmessenger.messenger"
    private static let signposter = OSSignposter(subsystem: subsystem, category: "perf")
    // Points-of-interest events (hangs, first frame) show up in Time
    // Profiler's track without opening the os_signpost instrument.
    private static let poi = OSSignposter(logHandle: OSLog(subsystem: subsystem, category: .pointsOfInterest))

    /// An open interval. end() closes the signpost and, when the elapsed time
    /// beats the span's budget, files a "slow" ledger event.
    public struct Span {
        fileprivate let name: StaticString
        fileprivate let slowMs: Double
        fileprivate let start: DispatchTime
        fileprivate let state: OSSignpostIntervalState

        /// `record: false` closes the signpost without a ledger event — for
        /// spans that ended abnormally (a failed socket connect isn't a slow
        /// one) where a duration would mislead.
        public func end(_ detail: String? = nil, record: Bool = true) {
            Perf.endSpan(self, detail: detail, record: record)
        }
    }

    public static func begin(_ name: StaticString, slowMs: Double = 500) -> Span {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval(name, id: id)
        return Span(name: name, slowMs: slowMs, start: .now(), state: state)
    }

    private static func endSpan(_ span: Span, detail: String?, record: Bool) {
        if let detail {
            // Public, or trace exports show "<private>" (learned from the
            // 2026-07-20 session). Details are paths/counts, never content,
            // and signposts never leave the device.
            signposter.endInterval(span.name, span.state, "\(detail, privacy: .public)")
        } else {
            signposter.endInterval(span.name, span.state)
        }
        guard record else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- span.start.uptimeNanoseconds) / 1e6
        if ms >= span.slowMs {
            self.record(kind: "slow", name: "\(span.name)", ms: ms, detail: detail)
        }
    }

    // MARK: - Ledger events

    // A floor so a repeating condition (a socket retrying a dead host) can't
    // flood the ledger: at most one event per name AND detail per 30s window.
    // Keyed on the detail too, so one space failing nonstop can't hide another
    // space's reconnects behind its own. Slow spans skip the floor — each one
    // is a distinct cut.
    private static var eventFloor: [String: DispatchTime] = [:]

    /// A noteworthy moment with no duration (e.g. "socket.reconnect").
    public static func event(_ name: StaticString, detail: String? = nil) {
        guard isRecording else { return }
        let key = Self.floorKey(name, detail)
        lock.lock()
        if let last = eventFloor[key],
           DispatchTime.now().uptimeNanoseconds &- last.uptimeNanoseconds < 30_000_000_000 {
            lock.unlock()
            return
        }
        eventFloor[key] = .now()
        lock.unlock()
        poi.emitEvent(name)
        record(kind: "note", name: "\(name)", ms: nil, detail: detail)
    }

    static func floorKey(_ name: StaticString, _ detail: String?) -> String {
        "\(name)|\(detail ?? "")"
    }

    /// The watchdog's report: main was wedged for ~ms.
    static func recordHang(ms: Double) {
        poi.emitEvent("hang")
        record(kind: "hang", name: "main.hang", ms: ms, detail: nil)
    }

    /// The hitch recorder's report: a rendered-frame gap of ~ms (iOS).
    static func recordHitch(ms: Double) {
        poi.emitEvent("hitch")
        record(kind: "hitch", name: "frame.hitch", ms: ms, detail: nil)
    }

    private static var firstFrameNoted = false

    /// Called by the app when its first real screen is up — the honest
    /// "launch felt like this" number (since install(), not process start;
    /// MetricKit's launch histograms cover the pre-main part).
    public static func noteFirstFrame() {
        lock.lock()
        let already = firstFrameNoted
        firstFrameNoted = true
        let since = Double(DispatchTime.now().uptimeNanoseconds &- installedAt.uptimeNanoseconds) / 1e6
        lock.unlock()
        guard !already else { return }
        poi.emitEvent("firstFrame")
        record(kind: "boot", name: "boot.firstFrame", ms: since, detail: nil)
    }

    static func record(kind: String, name: String, ms: Double?, detail: String?) {
        guard isRecording else { return }
        let event = PerfEvent(t: Int64(Date().timeIntervalSince1970 * 1000),
                              kind: kind, name: name,
                              ms: ms.map { ($0 * 10).rounded() / 10 }, detail: detail)
        PerfLedger.shared.append(event)
    }

    // MARK: - Files & export

    static var logsDir: URL {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var eventsURL: URL { logsDir.appendingPathComponent("perf-events.jsonl") }
    static var diagnosticsDir: URL {
        let dir = logsDir.appendingPathComponent("perf-diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Everything recorded so far, oldest first (current + rotated file).
    public static func recordedEvents() -> [PerfEvent] {
        let prev = (try? String(contentsOf: PerfLedger.rotatedURL, encoding: .utf8)) ?? ""
        let cur = (try? String(contentsOf: eventsURL, encoding: .utf8)) ?? ""
        return PerfEvent.parse(jsonl: prev + cur)
    }

    /// Assemble the shareable report (device/OS/app + the ledger + the most
    /// recent MetricKit payloads, size-capped) and return its file URL.
    /// Blocking file IO — call off the main actor.
    public static func assembleExport() -> URL? {
        var diags: [String] = []
        if let names = try? FileManager.default.contentsOfDirectory(atPath: diagnosticsDir.path) {
            // Filenames start with an ISO timestamp, so lexicographic = chronological.
            for name in names.sorted().reversed() {
                guard let data = try? Data(contentsOf: diagnosticsDir.appendingPathComponent(name)),
                      let json = String(data: data, encoding: .utf8) else { continue }
                diags.append(json)
            }
        }
        let info = Bundle.main.infoDictionary
        let export = PerfExport(
            app: Bundle.main.bundleIdentifier ?? "?",
            version: "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))",
            os: ProcessInfo.processInfo.operatingSystemVersionString,
            device: hardwareModel(),
            generated: Int64(Date().timeIntervalSince1970 * 1000),
            events: recordedEvents(),
            metrickit: PerfExport.capDiagnostics(diags, maxBytes: 2_000_000))
        guard let data = try? JSONEncoder().encode(export) else { return nil }
        let url = logsDir.appendingPathComponent("performance-report.json")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }

    /// Wipe the ledger + collected payloads (the Settings "clear" affordance).
    public static func clearRecorded() {
        PerfLedger.shared.clear()
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: diagnosticsDir.path) {
            for name in names { try? fm.removeItem(at: diagnosticsDir.appendingPathComponent(name)) }
        }
    }

    /// "hw.machine" (iPhone17,1 / Mac15,6) — a model id, not an identifier of
    /// the person; it's what makes a hang report actionable across devices.
    private static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "?" }
        var chars = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &chars, &size, nil, 0)
        return String(cString: chars)
    }
}

// MARK: - The on-disk ledger

/// Serialized appends to perf-events.jsonl with ClickLab-style rotation: the
/// file caps at ~512KB and rotates once to .prev — the interesting window is
/// recent, and unbounded append only grows.
final class PerfLedger {
    static let shared = PerfLedger()
    static var rotatedURL: URL { Perf.eventsURL.deletingPathExtension().appendingPathExtension("prev.jsonl") }

    private let queue = DispatchQueue(label: "lchat.perf.ledger", qos: .utility)
    private var handle: FileHandle?
    private var bytes: Int = -1 // unknown until first append

    func append(_ event: PerfEvent) {
        queue.async { [self] in
            guard var data = try? JSONEncoder().encode(event) else { return }
            data.append(0x0A)
            let url = Perf.eventsURL
            if bytes < 0 {
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                bytes = (attrs?[.size] as? Int) ?? 0
            }
            if bytes > 512 * 1024 {
                try? handle?.close()
                handle = nil
                try? FileManager.default.removeItem(at: Self.rotatedURL)
                try? FileManager.default.moveItem(at: url, to: Self.rotatedURL)
                bytes = 0
            }
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            try? handle?.write(contentsOf: data)
            bytes += data.count
        }
    }

    func clear() {
        queue.async { [self] in
            try? handle?.close()
            handle = nil
            bytes = 0
            try? FileManager.default.removeItem(at: Perf.eventsURL)
            try? FileManager.default.removeItem(at: Self.rotatedURL)
        }
    }
}

// MARK: - Event & export shapes (pure; pinned by PerfTests)

/// One ledger line. Kinds: "slow" (a span beat its budget), "hang" (main
/// thread wedged), "boot" (first frame), "note" (an event), "metric" /
/// "diag" (MetricKit arrivals).
public struct PerfEvent: Codable, Equatable, Sendable {
    public var t: Int64       // epoch ms
    public var kind: String
    public var name: String
    public var ms: Double?
    public var detail: String?

    public init(t: Int64, kind: String, name: String, ms: Double? = nil, detail: String? = nil) {
        self.t = t; self.kind = kind; self.name = name; self.ms = ms; self.detail = detail
    }

    /// Lenient JSONL parse: a torn or garbage line (a crash mid-append) skips,
    /// never sinks the export.
    public static func parse(jsonl: String) -> [PerfEvent] {
        jsonl.split(separator: "\n").compactMap {
            try? JSONDecoder().decode(PerfEvent.self, from: Data($0.utf8))
        }
    }

    /// The Settings footer's one-liner: counts, pluralised, worst slow span
    /// last. Nil when there's nothing to say.
    public static func summary(_ events: [PerfEvent]) -> String? {
        let hangs = events.filter { $0.kind == "hang" }.count
        let hitches = events.filter { $0.kind == "hitch" }.count
        let slows = events.filter { $0.kind == "slow" }
        guard hangs > 0 || hitches > 0 || !slows.isEmpty else { return nil }
        var parts: [String] = []
        if hangs > 0 {
            parts.append("\(hangs.formatted()) \(hangs == 1 ? "hang" : "hangs")")
        }
        if hitches > 0 {
            parts.append("\(hitches.formatted()) \(hitches == 1 ? "hitch" : "hitches")")
        }
        if !slows.isEmpty {
            parts.append("\(slows.count.formatted()) slow \(slows.count == 1 ? "moment" : "moments")")
        }
        if let worst = slows.max(by: { ($0.ms ?? 0) < ($1.ms ?? 0) }), let ms = worst.ms {
            parts.append("worst \(worst.name) \((ms / 1000).formatted(.number.precision(.fractionLength(1))))s")
        }
        return parts.joined(separator: " · ")
    }
}

/// The shareable report — also the unit a future opt-in stream would POST to
/// a webhook-ingest feed, so its shape is deliberately self-contained.
public struct PerfExport: Codable {
    public var app: String
    public var version: String
    public var os: String
    public var device: String
    public var generated: Int64
    public var events: [PerfEvent]
    public var metrickit: [String] // raw MetricKit payload JSONs, newest first

    /// Keep the newest payloads under a byte budget — hang diagnostics carry
    /// full call trees and a report must stay shareable, not gigantic.
    public static func capDiagnostics(_ newestFirst: [String], maxBytes: Int) -> [String] {
        var kept: [String] = []
        var total = 0
        for json in newestFirst {
            let size = json.utf8.count
            if total + size > maxBytes { break }
            kept.append(json)
            total += size
        }
        return kept
    }
}
