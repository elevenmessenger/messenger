import CoreGraphics

// 🤖 The feed's scroll-position arithmetic, pulled out of the view so it can be
// tested without mounting one. Two callers on the Mac feed
// (LChatMac/NativeFeedView.swift) share it: the per-thread scroll memory, and
// the re-anchor that keeps the viewport still while older history splices in
// above it. Both need the SAME reading — "which row is the reader looking at,
// and where in the viewport does it sit" — so it lives in one place.
public enum FeedGeometry {

    // The row nearest the viewport's centre, plus its top's 0…1 travel within
    // the viewport: scrollTo(rowID, anchor: .init(x: 0, y: fraction)) puts it
    // back exactly where it was.
    //
    // `rows` are the materialised rows' frames in the scroll content's
    // coordinate space (the feed's named space, so minY is measured from the
    // viewport's top: a row on screen has 0 <= minY <= viewportHeight).
    //
    // Prefers a FULLY visible row — a partially-visible one's fraction is
    // outside 0…1 and can't be expressed as a UnitPoint. When none is (one
    // bubble taller than the viewport — a long code block — fills the screen)
    // it anchors that giant row's top, which is the closest honest reading:
    // scrollTo can't say "this row's top, minus 300pt".
    public static func centreRow(rows: [Int64: CGRect],
                                 viewportHeight: CGFloat) -> NativeFeedModelCache.FeedScrollAnchor? {
        guard viewportHeight > 0, !rows.isEmpty else { return nil }
        let mid = viewportHeight / 2
        guard let ref = rows
            .filter({ $0.value.minY >= 0 && $0.value.maxY <= viewportHeight })
            .min(by: { abs($0.value.midY - mid) < abs($1.value.midY - mid) })
        else {
            // Deterministic pick: several rows can straddle the centre line
            // only if they overlap, but `first(where:)` over a dictionary is
            // order-dependent, so choose the topmost.
            if let giant = rows
                .filter({ $0.value.minY < mid && $0.value.maxY > mid })
                .min(by: { $0.value.minY < $1.value.minY }) {
                return .init(rowID: giant.key, fraction: 0)
            }
            return nil
        }
        let denom = viewportHeight - ref.value.height
        let fraction = denom > 0 ? max(0, min(1, ref.value.minY / denom)) : 0
        return .init(rowID: ref.key, fraction: fraction)
    }

    // Whether the newest row is close enough to the bottom to count as "the
    // reader is at the bottom" — the gate on following new arrivals, and (in
    // the scroll memory) on storing no anchor at all.
    public static func isNearBottom(lastRow: CGRect?, viewportHeight: CGFloat,
                                    slack: CGFloat = 150) -> Bool {
        guard let lastRow else { return false }
        return lastRow.maxY <= viewportHeight + slack
    }
}
