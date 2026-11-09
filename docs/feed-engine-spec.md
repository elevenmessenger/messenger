# 🤖 Feed engine spec (iOS + Mac)

Status, 2026-11-09: **the Mac half is built and on `main`.** The AppKit table
is the default (#1596 to #1627), steps 1 to 4 and step 6 for the Mac are done,
and step 5 (deleting the stack) is a draft PR that merges once 0.9.15 has had
time with members. On iOS, only stable row identity has landed; its
`StockChatFeed` doesn't read the change log yet.
Written 2026-10-30 as a draft for discussion, and kept as the record of why.

## Why this exists

James, in the main thread: the native conversation view is "*way* worse than
on the web" — his own message, sent *from* the Mac app, showed up in the web
app first. The question that followed was whether to rewrite the native apps
from scratch, against a spec derived from what they already do.

The answer this document commits to: **rebuild the feed, not the apps.**
Sign-in, spaces, push, crypto and ThreadStore aren't what's slow, and they
carry months of fixed bugs. The feed is where nearly all the native
performance work of the last quarter has gone (scroll pinning, measured
heights, render windows, hover chrome — see `docs/performance.md`), and that
work keeps patching one shape of problem: the feed is built on a container
that can't tell us where its rows are.

What the investigation found (2026-10-30):

1. **Row identity changed under our own sends.** Rows were keyed on the
   server message id. An optimistic copy shows instantly under a synthetic
   pending id; its echo swaps in the real id, so the Mac destroyed and
   rebuilt the bubble (with a fade) and ran the bottom-pin twice, and iOS
   took a structural reload and re-measure. The web keys rows on the client
   id for life (`chat.js`: `"c"+cid`) and never rebuilds. **Fixed by step 1**
   (`Message.viewID`).
2. **Per-message work is linear in loaded rows.** Each publish copies
   `messages`, and its `didSet` re-walks it for `mainFeedItems` and
   `threadListItems`; containers then diff or re-key the whole list.
   (`docs/performance.md § The shared model's gates` measures it at ~0.14µs
   per loaded row per message — small alone, but it is paid on every frame
   that touches the list, and every container pass re-pays it.)
3. **The Mac container is a SwiftUI `ScrollView` over a plain `VStack`**,
   capped to a 60-row render window, with a `GeometryReader` probe per row
   and verify-and-retry loops (`pinUntilSettled`, `settleBottomGently`) to
   land at the bottom. (It was a `LazyVStack`; the lazy stack's row-phase
   cache showed up in hang samples, so it became an eager stack with a
   window.) SwiftUI only reports where rows are after it has laid them out,
   so landing at the bottom is scroll → check → retry, and every arrival
   lays out the whole window: `./tools/dev perf mac` counts 126 geometry
   probes and ~58ms of Debug main-thread CPU for a single arrival.

iOS is already on a better footing: `StockChatFeed` is a
`UICollectionView` + diffable data source with exact, persisted row heights.
Much of this spec is "do on the Mac what iOS already learned, and stop both
of them re-deriving the whole list per message."

## Scope

In: the chat feed — the model's fold into feed rows (`ChatFeedModel`), the
scroll container (`NativeFeedView` on Mac, `StockChatFeed` on iOS), and the
row/bubble views (`MessageBubble`, `FeedMessageRow`). The thread pane
(`ReplyThreadView`) follows the same rules.

Out: everything else in the apps. The event vectors
(`test/event-vectors/`) and the model's public contract stay exactly as they
are — the engine changes behind them, so web ↔ native parity is untouched.

## Budgets

Following `docs/performance.md`, budgets are **counted, not timed**,
wherever a count can express them (a red gate then means the work changed
shape, never that the machine was busy). Timed numbers are for
`./tools/dev perf mac` tables in PRs and for the on-device ledger
(`docs/native-perf.md`).

| Trigger | Budget (count gate) | Target (timed, Release, M1/A17) |
|---|---|---|
| Own send (Return → bubble) | 1 row built; 0 rows rebuilt on echo; ≤1 container apply per send *and* per echo | bubble in the same frame as the keypress |
| Live arrival | 1 row built; model work O(log n) in loaded rows; no walk of `messages` | row on screen ≤1 frame after decrypt finishes |
| Edit / reaction | 1 row reconfigured, 0 rows built elsewhere | same frame as the fold |
| Thread switch / open | one viewport of rows built, independent of history length | first frame ≤100ms warm, at 10k stored rows |
| Scroll-back page | one page of rows built; reader's visible row doesn't move (±1pt) | no `frame.hitch` |
| Late growth (unfurl, image) | 1 row re-measured; reader's visible row doesn't move unless pinned | — |
| Keystroke / presence / sidebar publish | 0 rows built, 0 feed passes (already gated on Mac) | — |

Decrypt, JSON decode, attributed-string/markdown build and blurhash decode
never run on the main thread.

## Invariants

1. **Row identity is `Message.viewID`, for life.** It never changes on echo,
   edit, reaction, re-pull or reconnect replay. Server work (edit, react,
   reply, jump, scroll-to) speaks `id`; containers translate with
   `ChatFeedModel.viewID(for:)`. *(Shipped in step 1.)*
2. **The model emits changes, not lists.** A fold produces a change set —
   inserted rows (with position), updated row ids, deleted row ids, a
   prepended page — and containers apply exactly that. `messages` stays as
   the source of truth (the vectors and the thread views read it), but no
   container diffs the whole list to find out what one message did.
3. **Derived state is maintained incrementally, with the full recompute as
   the test oracle.** Feed membership (`mainFeedItems`), reply tallies,
   `hasInlineChain`, the Threads list — each becomes an index updated per
   change. The existing full functions stay, unchanged, as the reference the
   tests compare against (`RollupIncrementalTests` is the pattern: a seeded
   random walk, fast path vs. full recompute, every step).
4. **A row's frame is exact before it is shown.** Heights come from the
   persisted measured-height cache keyed on *what the row draws* (the iOS
   rule — a short frame truncates the bubble). Late growth re-measures one
   row and compensates the offset.
5. **Bottom-pinned is state, not geometry.** The container holds "the reader
   is following the newest message" as an explicit flag, set and cleared by
   the reader's own scrolling. While it is set, an insert at the tail and
   the scroll to it are one transaction — no scroll-then-verify loop. While
   it is clear, nothing the model does moves the reader: arrivals,
   prepends and re-measures all anchor-compensate.
6. **The viewport is already composer-reduced.** Composer height changes
   adjust the inset; a pinned feed stays pinned through them.
7. **Thread-only replies never touch the feed** (they live in the pane);
   gather's membership-notice filter applies at the model, not per pass.

## Containers

- **iOS — keep `StockChatFeed`.** It already has exact heights, a permanent
  typing row and non-animated applies. Changes: apply change sets directly
  instead of rebuilding the snapshot from `current`; drop the per-apply
  `pairs` walk.
- **Mac — replace the SwiftUI stack.** A view-based `NSTableView` (single
  column, `heightOfRow` from the shared height cache, cell reuse) in an
  `NSScrollView`, hosting the shared SwiftUI bubble in each cell through
  `NSHostingView`. `docs/native-chat.md § Where SwiftUI will bite` named this
  escape hatch two releases ago; the pin loops, the render window and the
  per-row geometry probes are what we have been paying instead. The SwiftUI
  bubble stays shared — sharing leaf views never obliged sharing the
  container.

## What carries over (the constraints we've paid for)

Each of these is behaviour the new engine must keep, and each has a test or
a doc today:

- Optimistic send: pending → slow (5s, dimmed, VoiceOver "Still sending")
  → confirmed in place.
- Unread-cutoff initial anchor (first unread at the top), and restoring a
  saved scroll anchor per thread.
- History trim + trim hold while mounted; scroll-back paging from the local
  store before the network.
- Jump-to-message (and its "dance"), swipe-to-reply, long-press menu (iOS),
  hover strip with one tracking view per feed (Mac).
- Day separators and sender-run grouping computed over the *visible* list.
- Typing row as a permanent tail item; no batch animations on a custom
  layout (iOS — stacked cells).
- Accessibility: labelled controls, Dynamic Type at the largest sizes,
  Reduce Motion, state never by colour alone (CLAUDE.md § Conventions).

## Migration (each step a PR, each shippable alone)

Reordered 2026-11-05 on the numbers: the model's per-message cost is
~0.14µs per loaded row (tens of µs at a trimmed 200 rows), while the Mac
view pays ~58ms Debug per arrival. The container goes first; change sets
wait until a profile says the model matters.

1. **Stable row identity** — `Message.viewID`; Mac, iOS and the thread pane
   key rows on it. (#1593)
2. **`FeedTableView`, standalone** — the `NSTableView` container with its
   own counted gates (`FeedTableTests`), not wired into anything. Proves the
   contract before it touches a member's feed.
3. **Wire it into `NativeFeedView` behind a Debug flag**: the rows, the
   pin/follow state, scroll-back paging, jump-to-message, the saved scroll
   anchor, the typing row. Run the existing `LChatMacFeedTests` against
   both containers.
4. **Parity on the rest**: hover chrome, swipe, drag-and-drop, the menu
   catcher, unread anchor — then flip the default.
5. **Delete** the SwiftUI stack, the pin loops, the render window and the
   geometry probes one release later. Done in the step-5 PR (merges after
   0.9.15 has had time with members): `NativeFeedView` has one container,
   the `feedEngine` default and the Debug ▸ Message list switch are gone,
   and so are `FeedGeometry` and the off-screen probe tool that only the
   stack's pin rules used.
6. **Change sets + incremental indexes** in LChatCore (both platforms).

**Measured after step 3 (#1603, 2026-11-05)**, Debug CPU ms, classic theme, 200 / 1,000
loaded rows, table vs stack: switch 91 / 100 vs 264 / 281; first open 83 / 100
vs 237 / 254; text size 41 / 63 vs 90 / 88. But **arrival 33 / 47 vs 42 / 51**:
the table draws one row, yet the arrival still scales with history, because
every publish rebuilds and compares a row key for every loaded row. That
promotes step 6 for arrivals: the container now asks for "what changed" and
the model should answer it, instead of the view re-deriving the whole list.

**Step 6 landed for the Mac (#1609)**: the model logs `.appended` /
`.updated` / `.reset` per publish, and the table patches its row keys from
it. A live arrival now builds one key; its cost no longer grows with history
(table arrival-live 42 / 38.5ms vs stack 48 / 57ms, Debug). What's left is
~40ms (Debug) flat, which looks like SwiftUI re-evaluating the whole
`NativeFeedView` body for each publish (one profile, not yet isolated). Next:
host the table in a small child view that observes the model itself, so an
arrival doesn't re-run the chat view and composer. iOS's `StockChatFeed` can
read the same log (its per-apply `pairs` walk).

**Table made the default (#1627, 2026-11-06)**, after the row-parity audit
(#1624) and an independent review. Debug CPU ms, 200 / 1,000 loaded rows, the
shipping layout, one noisy run: arrival-live 30 / 34 vs stack ~46 to 59; switch
75 / 90 vs ~250 to 280. The child view above turned out not to be needed: a profile (#1620) found
`NativeFeedView`'s body is about 14 samples now, and what's left is one bubble
built twice, once to measure and once to draw. Rows are fresh
hosts that report their own height, so a late link card or a photo corrects
the row instead of clipping it. The stack's behaviour tests now run against
the table. Until step 5, `TEST_RUNNER_FEED_ENGINE=stack` re-ran them on the
stack and `defaults write com.elevenmessenger.messenger.mac feedEngine stack`
was the member-side way back; step 5 removes both. The stack-vs-table height
comparison (`TableParityTests`) became a table-only check: every row is at
least as tall as its own SwiftUI content wants, so a clipped row still fails.

Not verified: VoiceOver over the table has not been checked by hand, and the
test harness can't see SwiftUI's accessibility tree under either container.

## Open questions

- **NSTableView or NSCollectionView** for the Mac? Settled: `NSTableView`.
- **Selecting text across bubbles** (the #1 "not a real Mac app" tell in
  `native-chat.md`) — not done in step 4, so a follow-up.
- **Should the timed targets become gates?** There is no Mac CI runner, so
  today they can only be PR-table conventions.
