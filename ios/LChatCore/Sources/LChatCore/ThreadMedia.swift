import Foundation

// 🤖 Media, Links & Docs — the native twin of the web's pure extractor
// (web/static/threadmedia.js; spec docs/superpowers/specs/
// 2026-08-05-media-links-docs-design.md). Classifies a thread's stored,
// already-decrypted payloads into the three tabs. Pure functions in the
// shared core so iOS and Mac can't drift, pinned to the web extractor's
// rules by ThreadMediaTests (same fixtures as test/threadmedia.test.mjs).
//
// One deliberate divergence from the web's "skip typed app events" rule:
// MessageStore rows have already been through ChatFeedModel.renderable, which
// rewrites app events into `type: "chat"` projections with `action: true` —
// erasing the `type` discriminator the web filters on. So the native guard is
// on `action`, and it knowingly also skips a member's own /me lines (which
// the web's Links tab keeps when one carries a URL): the two shapes are
// indistinguishable in the store, and letting them through would fill the
// Links tab with app-event noise. The cost is a /me line's rare URL missing
// from Links on native — accepted until stored rows carry a discriminator.
public enum ThreadMedia {
    /// One tab entry: the source message's id + sender, plus the attachment
    /// (media/docs) or URL (links) needed to render without re-reading rows.
    public struct Entry: Identifiable, Sendable {
        public let sid: Int64
        public let ts: Int64 // ms — sender clock, falling back to server time
        public let uid: String
        public let name: String
        public let att: Attachment?
        public let url: URL?
        // An attachment id is unique per upload; a repeated URL in one message
        // is two rows (the web extractor's rule), so links key on position.
        public var id: String { att.map { "a\(sid):\($0.id)" } ?? "l\(sid):\(url?.absoluteString ?? "")" }

        /// The still to show/index for a media entry: a photo is itself, a
        /// video is its poster frame (whole videos never decrypt for a
        /// thumbnail or a label — the app's standing rule).
        public var stillAttachment: Attachment? {
            guard let att, att.isImage || att.isVideo else { return nil }
            if att.isVideo {
                guard let poster = att.poster, !poster.isEmpty else { return nil }
                var still = att
                still.id = poster
                still.type = "image/jpeg"
                still.poster = nil
                return still
            }
            return att
        }
    }

    public struct Tabs: Sendable {
        public var media: [Entry] = []
        public var links: [Entry] = []
        public var docs: [Entry] = []
        public var isEmpty: Bool { media.isEmpty && links.isEmpty && docs.isEmpty }
        public init() {}
    }

    /// One decrypted payload → its entries, or nil when the message
    /// contributes nothing. `at` is the server row's created_at (seconds).
    public static func extractEntries(_ p: MessagePayload, sid: Int64, at: Int64) -> Tabs? {
        // Renderable chat only (web: `if (data.type) return null` — reactions
        // and unknown kinds never reach the store, but guard anyway);
        // projections and /me action lines are invisible (see header note).
        guard p.isRenderableChat, p.action != true else { return nil }
        let ts = p.ts ?? at * 1000
        var out = Tabs()
        for a in p.attachments ?? [] {
            guard !a.id.isEmpty else { continue }
            let entry = Entry(sid: sid, ts: ts, uid: p.uid ?? "", name: p.name ?? "", att: a, url: nil)
            if a.isImage || a.isVideo { out.media.append(entry) } else { out.docs.append(entry) }
        }
        for url in allLinks(p.text ?? "") {
            out.links.append(Entry(sid: sid, ts: ts, uid: p.uid ?? "", name: p.name ?? "", att: nil, url: url))
        }
        return out.isEmpty ? nil : out
    }

    /// Fold a thread's stored rows (any order) into sorted tabs, newest
    /// message first — the whole per-open index. MessageStore rows are
    /// tombstone-free and unique by id, so no seen-set is needed here.
    public static func extractAll(_ rows: [MessageStore.StoredMessage]) -> Tabs {
        var out = Tabs()
        for row in rows {
            guard let ex = extractEntries(row.payload, sid: row.id, at: row.at) else { continue }
            out.media.append(contentsOf: ex.media)
            out.links.append(contentsOf: ex.links)
            out.docs.append(contentsOf: ex.docs)
        }
        out.media.sort { $0.sid > $1.sid }
        out.links.sort { $0.sid > $1.sid }
        out.docs.sort { $0.sid > $1.sid }
        return out
    }

    /// Hide muted/blocked senders at query time (the web filters its index
    /// the same way), so un-muting needs no re-extraction.
    public static func filtered(_ entries: [Entry], hiddenUids: Set<String>) -> [Entry] {
        hiddenUids.isEmpty ? entries : entries.filter { !hiddenUids.contains($0.uid) }
    }

    /// Search within a tab (web threadmedia filterEntries): a case-insensitive
    /// substring over what each entry actually shows — the sender's name
    /// (every tab), the URL and its unfurl title (links; `titleFor` returns
    /// the title if it's been fetched, else nil), the filename (docs, and
    /// media that carry one), and — native only — what's IN a photo:
    /// `imageTextFor(stillBlobID)` returns the indexed labels + recognised
    /// text (ImageSearchIndex), already lowercased. Blank query = everything.
    public static func filtered(_ entries: [Entry], query: String,
                                titleFor: (URL) -> String? = { _ in nil },
                                imageTextFor: (String) -> String? = { _ in nil }) -> [Entry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { e in
            if e.name.lowercased().contains(q) { return true }
            if let url = e.url {
                if url.absoluteString.lowercased().contains(q) { return true }
                if let t = titleFor(url), t.lowercased().contains(q) { return true }
            }
            if let n = e.att?.name, n.lowercased().contains(q) { return true }
            if let still = e.stillAttachment, let t = imageTextFor(still.id), t.contains(q) { return true }
            return false
        }
    }

    /// "August 2026" — the month section header (web threadmedia monthLabel).
    public static func monthLabel(_ tsMs: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000)
            .formatted(.dateTime.month(.wide).year())
    }

    public struct MonthBucket: Identifiable, Sendable {
        public let key: String
        public let label: String
        public var items: [Entry]
        public var id: String { key }
    }

    /// Group an already-sorted (newest-first) entry list into month sections.
    /// Consecutive grouping is enough BECAUSE the input is sorted.
    public static func bucketByMonth(_ entries: [Entry]) -> [MonthBucket] {
        var out: [MonthBucket] = []
        let cal = Calendar.current
        for e in entries {
            let d = Date(timeIntervalSince1970: TimeInterval(e.ts) / 1000)
            let c = cal.dateComponents([.year, .month], from: d)
            let key = "\(c.year ?? 0)-\(c.month ?? 0)"
            if out.last?.key != key {
                out.append(MonthBucket(key: key, label: monthLabel(e.ts), items: []))
            }
            out[out.count - 1].items.append(e)
        }
        return out
    }
}
