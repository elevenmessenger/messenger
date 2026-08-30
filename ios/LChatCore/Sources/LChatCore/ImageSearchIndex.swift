import Foundation
import Vision

// 🤖 Photos-style search over a chat's shared pictures — native-first, and
// deliberately so: Apple's Vision framework runs ON DEVICE, so the decrypted
// bytes never leave the machine that already holds them, and the E2EE rule
// holds exactly as it does for the feed rendering the same photos. (Web has
// no free on-device classifier — a model download is the price of parity
// there; scoped "native-only for v1", docs/superpowers/plans/
// 2026-08-28-media-links-docs-native.md § Image search.)
//
// Two passes over each still (videos → poster), persisted per blob in
// MessageStore's image_index (derived plaintext beside the decrypted payloads
// it came from — never on a server), each row stamped with how far it got:
//
//   pass 1, ver 1 — scene/object classification (Vision's ~1,300 labels:
//     "dog", "beach", "receipt"). ~0.1s a photo, so "dog" works within
//     seconds of opening.
//   pass 2, ver 2 — accurate text recognition, the sleeper hit in a chat
//     (screenshots, whiteboards, menus, boarding passes). ~0.2s a photo once
//     warm — but Vision COMPILES the text model on its first use per machine
//     (measured: 58s on an M-series Mac, 0.2s ever after), so the pass runs
//     second and the compile is warmed in parallel with pass 1, never in
//     front of the counter. (Seen as "Indexing photos… 0 of 251" for a
//     minute, 2026-08-29, before this split.)
//
// Proportional to the thread's photos, narrated inline with Stop, resumable
// (every row lands as it's done), one image at a time off the main actor.
@MainActor
public final class ImageSearchIndex: ObservableObject {
    /// A row at this version is complete; bump when the recipe changes so
    /// older rows re-index on next open.
    public static let version = 2
    static let labelsVersion = 1

    @Published public private(set) var running = false
    @Published public private(set) var progress: String?
    /// Bumps as each photo's row lands — search UIs re-filter on it.
    @Published public private(set) var tick = 0

    private var instance: String?
    private var rows: [String: MessageStore.ImageIndexRow] = [:] // blob id → what's in it
    private var searchText: [String: String] = [:] // blob id → lowercased haystack
    private var labelQueue: [Attachment] = []
    private var textQueue: [Attachment] = []
    private var queued: Set<String> = []
    private var loaded = false
    private var task: Task<Void, Never>?
    private static var ocrWarmed = false

    public init() {}

    /// The indexed haystack for a still (labels + recognised text so far,
    /// lowercased), nil until that photo has been looked at.
    public func textFor(_ blobID: String) -> String? { searchText[blobID] }

    /// Everything known about a still, for UI that wants to show labels.
    public func row(_ blobID: String) -> MessageStore.ImageIndexRow? { rows[blobID] }

    /// Queue every media entry's still that isn't fully indexed yet and start
    /// (or keep) the worker draining. Re-entrant: each backfill page calls
    /// this with the grown list and only the new stills enqueue.
    public func ensure(instance inst: String, entries: [ThreadMedia.Entry],
                       load: @escaping (Attachment) async -> Data?) {
        if instance != inst {
            instance = inst
            rows = [:]
            searchText = [:]
            labelQueue = []
            textQueue = []
            queued = []
            loaded = false
        }
        let stills = entries.compactMap { $0.stillAttachment }
        Task {
            // One read of the instance's persisted index on first use; the
            // in-memory map is the working copy from then on.
            if !loaded {
                let known = await MessageStore.shared.imageIndex(instance: inst, minVersion: Self.labelsVersion)
                guard instance == inst else { return }
                for (blob, row) in known { adopt(blob, row) }
                loaded = true
            }
            var fresh = 0
            for still in stills where !queued.contains(still.id) {
                let ver = rows[still.id]?.ver ?? 0
                if ver >= Self.version { continue }
                queued.insert(still.id)
                if ver >= Self.labelsVersion { textQueue.append(still) } else { labelQueue.append(still) }
                fresh += 1
            }
            guard fresh > 0 else { return }
            startIfIdle(load: load)
        }
    }

    public func cancel() {
        task?.cancel()
    }

    private func adopt(_ blob: String, _ row: MessageStore.ImageIndexRow) {
        rows[blob] = row
        searchText[blob] = Self.haystack(labels: row.labels, text: row.text)
    }

    private func startIfIdle(load: @escaping (Attachment) async -> Data?) {
        guard task == nil, let inst = instance else { return }
        running = true
        progress = Self.progressLabel(reading: labelQueue.isEmpty, done: 0,
                                      total: labelQueue.isEmpty ? textQueue.count : labelQueue.count)
        // Warm the text model's one-off compile while pass 1 runs, so pass 2
        // starts at full speed instead of parking on its first photo.
        if !Self.ocrWarmed {
            Self.ocrWarmed = true
            Task.detached(priority: .utility) { Self.warmOCR() }
        }
        task = Task { [weak self] in
            await self?.drain(instance: inst, load: load)
            await MainActor.run {
                guard let self else { return }
                self.running = false
                self.progress = nil
                self.task = nil
                // A cancelled pass leaves its unvisited stills queued; the
                // next ensure() picks them straight back up.
            }
        }
    }

    private func drain(instance inst: String, load: @escaping (Attachment) async -> Data?) async {
        // Pass 1 for everything waiting, then pass 2 — a still that arrives
        // mid-pass-2 (a backfill page) gets its labels first, then its text.
        while !Task.isCancelled, !labelQueue.isEmpty || !textQueue.isEmpty {
            let reading = labelQueue.isEmpty
            let total = reading ? textQueue.count : labelQueue.count
            var done = 0
            while !Task.isCancelled, let still = reading ? textQueue.first : labelQueue.first {
                if reading { textQueue.removeFirst() } else { labelQueue.removeFirst() }
                progress = Self.progressLabel(reading: reading, done: done, total: total)
                if let data = await load(still) {
                    // Vision is CPU/ANE-bound and synchronous — never on the
                    // main actor. One image at a time keeps memory flat.
                    let prior = rows[still.id]
                    let row = await Task.detached(priority: .utility) {
                        reading ? Self.readText(data, labels: prior?.labels ?? []) : Self.classify(data)
                    }.value
                    if Task.isCancelled { break }
                    await MessageStore.shared.setImageIndex(instance: inst, blob: still.id, row: row)
                    guard instance == inst else { return }
                    adopt(still.id, row)
                    if !reading { textQueue.append(still) } else { queued.remove(still.id) }
                    tick += 1
                } else {
                    queued.remove(still.id)
                }
                done += 1
                progress = Self.progressLabel(reading: reading, done: done, total: total)
                if !reading, labelQueue.isEmpty { break } // pass 1 drained: on to the text
            }
        }
    }

    // ---- the recipe (pure, off-actor) ------------------------------------

    /// Pass 1: what's in the picture. A failure (undecodable image, an
    /// unsupported format) indexes as empty rather than retrying forever.
    nonisolated static func classify(_ data: Data) -> MessageStore.ImageIndexRow {
        let req = VNClassifyImageRequest()
        try? VNImageRequestHandler(data: data, options: [:]).perform([req])
        // Apple's own idiom for "labels a person would agree with": keep an
        // observation only where the model is ≥90% precise at ≥1% recall.
        let labels = (req.results ?? [])
            .filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .map { normaliseLabel($0.identifier) }
        return MessageStore.ImageIndexRow(labels: labels, text: "", ver: labelsVersion)
    }

    /// Pass 2: the words in the picture, merged onto pass 1's labels.
    nonisolated static func readText(_ data: Data, labels: [String]) -> MessageStore.ImageIndexRow {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        try? VNImageRequestHandler(data: data, options: [:]).perform([req])
        let text = (req.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
        return MessageStore.ImageIndexRow(labels: labels, text: text, ver: version)
    }

    /// Trip the text model's compile on a 1×1 image so the real pass never
    /// waits for it. Vision caches the compiled model on disk, so this is
    /// cheap on every launch but the first on a machine.
    nonisolated static func warmOCR() {
        var px: [UInt8] = [255, 255, 255, 255]
        let ctx = px.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let cg = ctx?.makeImage() else { return }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    }

    /// Vision identifiers read "birthday_cake"; people type "birthday cake".
    nonisolated static func normaliseLabel(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: " ").lowercased()
    }

    /// The lowercased haystack the media search substring-matches.
    nonisolated static func haystack(labels: [String], text: String) -> String {
        (labels.joined(separator: " ") + "\n" + text).lowercased()
    }

    /// "Indexing photos… 12 of 340" / "Reading text in photos… 12 of 340" —
    /// counts localised.
    nonisolated static func progressLabel(reading: Bool, done: Int, total: Int) -> String {
        let verb = reading ? "Reading text in photos…" : "Indexing photos…"
        return total > 0 ? "\(verb) \(done.formatted()) of \(total.formatted())" : verb
    }
}
