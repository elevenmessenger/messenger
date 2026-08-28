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
// Two requests per still: scene/object classification (Vision's ~1,300
// labels — "dog", "beach", "receipt") and text recognition, which is the
// sleeper hit in a chat: screenshots, whiteboards, menus, boarding passes.
// Results persist in MessageStore's image_index (derived plaintext beside the
// decrypted payloads it came from — never on a server), so each photo is
// looked at once per recipe version. The pass is proportional to the
// thread's photos, narrated inline with Stop, resumable (every photo's row
// lands as it's done), and runs one image at a time off the main actor.
@MainActor
public final class ImageSearchIndex: ObservableObject {
    /// Bump when the recipe changes (new request types, thresholds): rows
    /// older than this re-index on next open.
    public static let version = 1

    @Published public private(set) var running = false
    @Published public private(set) var progress: String?
    /// Bumps as each photo's row lands — search UIs re-filter on it.
    @Published public private(set) var tick = 0

    private var instance: String?
    private var rows: [String: MessageStore.ImageIndexRow] = [:] // blob id → what's in it
    private var searchText: [String: String] = [:] // blob id → lowercased haystack
    private var queue: [Attachment] = []
    private var queued: Set<String> = []
    private var total = 0
    private var done = 0
    private var task: Task<Void, Never>?

    public init() {}

    /// The indexed haystack for a still (labels + recognised text, lowercased),
    /// nil until that photo has been looked at.
    public func textFor(_ blobID: String) -> String? { searchText[blobID] }

    /// Everything known about a still, for UI that wants to show labels.
    public func row(_ blobID: String) -> MessageStore.ImageIndexRow? { rows[blobID] }

    /// Queue every media entry's still that isn't indexed yet and start (or
    /// keep) the worker draining. Re-entrant: each backfill page calls this
    /// with the grown list and only the new stills enqueue.
    public func ensure(instance inst: String, entries: [ThreadMedia.Entry],
                       load: @escaping (Attachment) async -> Data?) {
        if instance != inst {
            instance = inst
            rows = [:]
            searchText = [:]
            queue = []
            queued = []
            total = 0
            done = 0
        }
        let stills = entries.compactMap { $0.stillAttachment }
        Task {
            // One read of the instance's persisted index on first use; the
            // in-memory map is the working copy from then on.
            if rows.isEmpty {
                let known = await MessageStore.shared.imageIndex(instance: inst, minVersion: Self.version)
                guard instance == inst else { return }
                for (blob, row) in known { adopt(blob, row) }
            }
            var fresh = 0
            for still in stills where rows[still.id] == nil && !queued.contains(still.id) {
                queued.insert(still.id)
                queue.append(still)
                fresh += 1
            }
            guard fresh > 0 else { return }
            total += fresh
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
        progress = Self.progressLabel(done: done, total: total)
        task = Task { [weak self] in
            await self?.drain(instance: inst, load: load)
            await MainActor.run {
                guard let self else { return }
                self.running = false
                self.progress = nil
                self.task = nil
                // A cancelled pass leaves its unvisited stills queued; the
                // next ensure() picks them straight back up.
                if self.queue.isEmpty { self.total = 0; self.done = 0 }
            }
        }
    }

    private func drain(instance inst: String, load: @escaping (Attachment) async -> Data?) async {
        while !Task.isCancelled, !queue.isEmpty {
            let still = queue.removeFirst()
            guard let data = await load(still) else {
                queued.remove(still.id)
                done += 1
                progress = Self.progressLabel(done: done, total: total)
                continue
            }
            // Vision is CPU/ANE-bound and synchronous — never on the main
            // actor. One image at a time keeps memory flat.
            let row = await Task.detached(priority: .utility) { Self.inspect(data) }.value
            if Task.isCancelled { break }
            await MessageStore.shared.setImageIndex(instance: inst, blob: still.id,
                                                    row: row, version: Self.version)
            guard instance == inst else { return }
            adopt(still.id, row)
            queued.remove(still.id)
            done += 1
            progress = Self.progressLabel(done: done, total: total)
            tick += 1
        }
    }

    // ---- the recipe (pure, off-actor) ------------------------------------

    /// Run Vision over one image's bytes. A failure (undecodable image, an
    /// unsupported format) indexes as empty rather than retrying forever.
    nonisolated static func inspect(_ data: Data) -> MessageStore.ImageIndexRow {
        let classify = VNClassifyImageRequest()
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLevel = .accurate
        ocr.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(data: data, options: [:])
        try? handler.perform([classify, ocr])
        // Apple's own idiom for "labels a person would agree with": keep an
        // observation only where the model is ≥90% precise at ≥1% recall.
        let labels = (classify.results ?? [])
            .filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .map { normaliseLabel($0.identifier) }
        let text = (ocr.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
        return MessageStore.ImageIndexRow(labels: labels, text: text)
    }

    /// Vision identifiers read "birthday_cake"; people type "birthday cake".
    nonisolated static func normaliseLabel(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: " ").lowercased()
    }

    /// The lowercased haystack the media search substring-matches.
    nonisolated static func haystack(labels: [String], text: String) -> String {
        (labels.joined(separator: " ") + "\n" + text).lowercased()
    }

    /// "Indexing photos… 12 of 340" — counts localised.
    nonisolated static func progressLabel(done: Int, total: Int) -> String {
        total > 0 ? "Indexing photos… \(done.formatted()) of \(total.formatted())" : "Indexing photos…"
    }
}
