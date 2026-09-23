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

    // Whether the newest row is genuinely resting at the viewport's bottom (a
    // tall chat pinned) or, for a chat too short to fill it, fully visible from
    // the top. The pin verify's question — and the one that decides whether a
    // cold feed is revealed or kept hidden for another round.
    //
    // `viewportHeight` is the SCROLL VIEW's own height, which on the Mac feed
    // is already the composer-reduced one: a bottom `safeAreaInset` shrinks the
    // scroll view's frame, so a pinned last row sits at ≈ viewportHeight and
    // nothing has to be subtracted for the band. (Measured off-screen, 2026-08:
    // a 500pt pane with a 120pt inset reports 380 and pins its last row at
    // 379.) Do not "correct" for the inset here — that double-count is what
    // made the verify never settle.
    //
    // Both rects are in the scroll content's space (a row on screen has
    // 0 <= minY <= viewportHeight). The rule's job is to tell a genuine pin
    // apart from the #900 wedge: a layout race can leave the offset past the
    // content's end with every row ABOVE the viewport at a NEGATIVE maxY, and
    // the bare `maxY <= height` test called that flush and revealed a blank
    // pane. A pinned last row has a POSITIVE maxY near the bottom; the lower
    // bound stays loose because a row still materialising at an estimated
    // height (and the typing bubble sitting below the newest row) must not flap
    // the verify.
    public static func lastRowIsFlush(last: CGRect?, first: CGRect?,
                                      viewportHeight: CGFloat) -> Bool {
        guard let last, viewportHeight > 0 else { return false }
        // Short chat: the whole log fits (content height = last.maxY -
        // first.minY, independent of the offset), top-aligned — flush means the
        // first row starts at/after the top and the last row's bottom isn't
        // shoved past the viewport bottom.
        if let first, last.maxY - first.minY <= viewportHeight {
            return first.minY >= -2 && last.maxY <= viewportHeight + 2
        }
        return last.maxY > viewportHeight * 0.5 && last.maxY <= viewportHeight + 2
    }

    // Whether the newest row is close enough to the bottom to count as "the
    // reader is at the bottom" — the gate on following new arrivals, and (in
    // the scroll memory) on storing no anchor at all.
    public static func isNearBottom(lastRow: CGRect?, viewportHeight: CGFloat,
                                    slack: CGFloat = 150) -> Bool {
        guard let lastRow else { return false }
        return lastRow.maxY <= viewportHeight + slack
    }

    // 🤖 The Mac feed's bubble stage: the pane minus equal 14pt margins,
    // capped at 660. Wider panes quantise to 16pt steps to limit rewrapping
    // during a divider drag; narrow panes use every point to keep the margins
    // equal.
    public static func stageWidth(paneWidth: CGFloat) -> CGFloat {
        let raw = min(660, max(0, paneWidth - 28))
        return paneWidth < 480 ? raw : (raw / 16).rounded(.down) * 16
    }

    // 🤖 The stage width a freshly-built feed starts at, before it has measured
    // its own pane. A chat switch rebuilds the feed view, and starting every
    // new one at a fixed guess meant every row laid out at the wrong width and
    // re-wrapped a pass later — under the open pin, whose first verify then
    // failed. The last width any feed measured is almost always right (the
    // window rarely changes between switches); the fixed guess stays as the
    // cold-launch fallback.
    public static let fallbackStageWidth: CGFloat = 368
    public static func seededStageWidth(lastPaneWidth: CGFloat?) -> CGFloat {
        guard let w = lastPaneWidth, w > 0 else { return fallbackStageWidth }
        return stageWidth(paneWidth: w)
    }
}
