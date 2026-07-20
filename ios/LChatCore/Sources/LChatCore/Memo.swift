import Foundation

// 🤖 A two-generation memo: the fix for the bubble caches' `removeAll()`
// eviction. The old crude cap wiped the ENTIRE memo whenever it filled, so
// after a while of normal multi-space use every thread open re-parsed and
// re-built every visible message on the main actor — measured on device
// 2026-07-20 as 1–3s opens (worst on markdown-heavy bot threads; issue
// #1210). Rotation keeps the hot set instead: when the hot generation
// fills it becomes the cold one (dropping the previous cold — the actually
// stale half), and a cold hit promotes back to hot. O(1), no timestamps,
// worst-case memory two generations.
struct Memo<Key: Hashable, Value> {
    private var hot: [Key: Value] = [:]
    private var cold: [Key: Value] = [:]
    private let cap: Int

    init(cap: Int = 600) { self.cap = cap }

    mutating func get(_ key: Key, _ build: () -> Value) -> Value {
        if let v = hot[key] { return v }
        if let v = cold[key] {
            promote(key, v)
            return v
        }
        let v = build()
        promote(key, v)
        return v
    }

    private mutating func promote(_ key: Key, _ v: Value) {
        if hot.count >= cap {
            cold = hot
            hot = [:]
        }
        hot[key] = v
    }
}
