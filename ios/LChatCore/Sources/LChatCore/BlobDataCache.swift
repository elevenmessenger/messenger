import Foundation

// In-memory LRU for decrypted attachment bytes (videos, files), keyed by blob
// id — so replaying a clip doesn't re-download and re-decrypt it. RAM only, by
// design: the E2E posture is that decrypted content never lands on disk unless
// the member deliberately saves it. The native twin of the web's blobURLs
// object-URL cache. Byte-capped, oldest-used evicted first.
@MainActor
public final class BlobDataCache {
    public static let shared = BlobDataCache()

    private var entries: [(id: String, data: Data)] = [] // front = most recent
    private let maxBytes = 256 << 20                     // ~256 MB of clips

    public func get(_ id: String) -> Data? {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let e = entries.remove(at: i)
        entries.insert(e, at: 0) // refresh recency
        return e.data
    }

    public func put(_ id: String, _ data: Data) {
        entries.removeAll { $0.id == id }
        entries.insert((id, data), at: 0)
        var total = entries.reduce(0) { $0 + $1.data.count }
        while total > maxBytes, let last = entries.popLast() {
            total -= last.data.count
        }
    }
}
