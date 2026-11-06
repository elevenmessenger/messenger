# 🤖 Mac feed performance: gates, measurements, profiles

The Mac app got slow without anyone noticing, one reasonable change at a time:
`sample` of the Debug app switching between long chats (October 2026) had the
main thread ~98% busy. Nothing on a PR would have caught it — there is no CI,
and "it feels fine on my machine" doesn't scale with history. This page is the
protection that replaced hope: three tools, all run by hand, all readable in
one sitting.

| Tool | What it answers | When |
|---|---|---|
| `./tools/dev test macfeed` | Did the feed's work change *shape*? (counted, never timed) | every PR touching the feed |
| `./tools/dev perf mac` | How much main-thread CPU does each trigger cost, and how did this branch move it? | PRs touching `NativeFeedView` / `ChatFeedModel` / `RootView` / a theme |
| `./tools/dev perf sample` | Where is the running app spending its main thread right now? | when something feels slow |
| `./tools/dev perf web` | How long does switching chats take in the **web** app, per theme? | PRs touching `shell.js`'s open path, `apps/chat.js` rendering, or a theme's CSS |

(The web app's tools are in [§ The web app](#the-web-app) below.)

**Which container:** the Mac transcript is an AppKit table (`FeedTableView`,
`docs/feed-engine-spec.md`). The SwiftUI stack stays for one release as the way
back, so most of this page still describes it: the gates below and the `window`
/ `all` layouts of `perf mac` measure the stack, and the `table` layout measures
what ships. The table's own gates are `TableFeedTests`, `FeedTableTests` and
`TableParityTests` — counted, like these: an arrival builds one row key and one
SwiftUI host; a change to one row rebuilds that row; Text Size and resizing
re-measure nothing; every kind of message is the same height in both containers.
The behaviour tests (`ArrivalPinTests`, `RevealedFeedTests`, …) read the offset
black-box and run on whatever ships; `TEST_RUNNER_FEED_ENGINE=stack ./tools/dev
test macfeed` runs them against the stack.

The convention (CLAUDE.md § Conventions): a PR touching `NativeFeedView`,
`ChatFeedModel`, `RootView` or a theme runs `./tools/dev test macfeed` and
pastes the `./tools/dev perf mac` table for base and branch into the PR body.

## The gates (`./tools/dev test macfeed`)

`ios/LChatMacFeedTests/FeedPerfGateTests.swift`, in the default suite. They
mount the REAL `NativeFeedView` the way the app does — behind the container's
`.equatable()`, re-initialised by container publishes, under RootView's own
window-level modifiers — and assert **counts** read from DEBUG counters
(`NativeFeedView._testRowBodies` / `_testFeedPasses` / `_testGatherFilters`,
`WindowPreferenceCounters`). No clock is read, so a red gate means the work
changed shape, never that the machine was busy.

What they guarantee, for the shipping layout (60-row render window, classic
theme):

- a **thread switch** or **first open** builds about one window of rows
  (≤ 120 — each row is built twice per mount, see below), and *the same
  number* at 1,000 loaded rows as at 200;
- an **arrival** builds the new row (≤ 2), not the feed;
- a **keystroke**, a **presence/sidebar publish** and an **unrelated
  MacAppState publish** build no rows and don't even re-run the feed's row
  list;
- a **Text Size change** rebuilds no row bodies (the size reaches rows through
  the environment);
- **scrolling back** to the window's top widens it by one window, not to the
  top of history;
- the **layout work** of a switch, an arrival and a Text Size change (row
  geometry probes: one per laid-out row per layout pass) is the same at 1,000
  loaded rows as at 200 — the scaling gate;
- RootView's **window-level modifiers** combine no preference key across the
  feed's rows;
- under **gather**, the row hover is **one** AppKit tracking view per feed
  (whatever the rows), a hover move re-runs at most two rows' hover chrome
  (no feed row, no feed pass), and a scroll under a still pointer moves the
  hover to the row now under it.

Every gate has been seen to fail; its comment says how, with the numbers. In
short: turning the render window off sends the switch/first-open gates to
2,000 rows; forcing `FeedRow.==` false sends arrival to 64 and Text Size to
60; forcing `NativeFeedView.==` false makes presence and app publishes re-run
the feed; reading `draft` in the row list makes keystrokes re-run it; widening
to the top builds 940 rows; the render window off also sends the scaling
gate's layout work ×5 (switch 1,224 → 6,024 probes); and the pre-#1572
rail-tooltip read at the window root combines `RailTooltipKey` 128× per
arrival (0 today); a per-row hover tracking view put back makes 61 views over
a gather feed (1 today), and every row's chrome observing one shared hovered
id re-runs 60 chrome bodies per hover move (≤ 2 today). Keystrokes and presence/app publishes run no layout probes
at all, window or not, so they are gated on not re-running the row list, and
their CPU scaling is report-only.

Run just the gates while iterating: `./tools/dev test macfeed FeedPerfGateTests`.

The full suite runs in two host processes: `WebFileUploadTests` gets its own.
After the rest of the suite has mounted its long feeds in one process, that
class's first test crashes (`EXC_BAD_ACCESS` in the test method as its
`NSOpenPanel` subclass comes up) — seen after `FeedScaleTests` and again after
the gates; every class passes alone and in pairs, and the cause is not yet
found. Isolating it keeps a red run meaning a real failure.

### Window-level modifiers live in one place

A preference read (`overlayPreferenceValue`, `onPreferenceChange`) or a drop
region (`onDrop`) high in the view tree makes SwiftUI combine that preference
across *everything beneath it* — every row of every mounted feed — on each
update. Those walks don't run any row bodies, so the feed-only harness could
never see them. So RootView's window-level reads and drop surfaces are two
shared ViewModifiers, `RootWindowChrome` and `DetailDropNet`
(`ios/LChatMac/RootView.swift`): RootView applies them, and the harness applies
the *same* ones over a long feed. **Anything new at window level that reads a
preference or declares a drop region goes in one of them.**

One gap, stated plainly: the drop net's walk combines a private SwiftUI
preference (`DropDestinationCustomConfigurationPref`) that no counter can
reach, and its CPU cost in the harness was inside the noise. It is covered by
the rule above and by `perf sample` (below), not by a gate.

## Measuring (`./tools/dev perf mac`)

```sh
git switch mac-feed-lazy-again && ./tools/dev perf mac   # the base
git switch my-branch          && ./tools/dev perf mac   # the branch: prints Δ vs the base run
```

It runs `FeedPerfScenarios` in its own xcodebuild (a few minutes; Debug — the
test host needs a testable build): every trigger × theme (classic, gather) ×
layout (`window` = the shipping render window, `all` = every loaded row, a
stand-in for the feed before #1573) × 200 and 1,000 loaded rows, plus
RootView's window-level modifiers on/off over an all-rows feed. Narrow it with
test names (`./tools/dev perf mac testGatherWindow`); compare against a
specific earlier run with `--against <sha>`.

Each run is appended (git sha, dirty flag, machine model, results) to
`<git common dir>/lchat-perf/mac-history.jsonl` — inside `.git`, so it is
never committed and every worktree of the clone shares it (a run on main and a
run on a branch checked out elsewhere compare). `LCHAT_PERF_HISTORY` overrides
the path. There are deliberately **no committed baseline numbers**: CPU time
only compares on one machine.

Reading the table:

```
scenario     theme    layout   rows  chrome    cpu ms   Δcpu  rows built     Δ  probes  passes  filters
switch       classic  window   1000  yes        320.7   +44%         120     0     360       5        0
```

- **cpu ms** — the median main-thread CPU time (`CLOCK_THREAD_CPUTIME_ID`)
  over the trigger's repeats. CPU, not wall time: the settle loops wait on
  `asyncAfter` beats, and wall time would mostly measure sleeps.
- **Δcpu** — against the same reading in the latest earlier run on this
  machine that has it, a run with no uncommitted changes preferred (so a
  work-in-progress run never displaces the base you meant to compare with);
  the header names the run(s). Swings of ±20% are noise (a build or the real
  app running beside it); believe a Δ that repeats.
- **rows built / probes / passes / filters** — the counts the gates use: row
  bodies built (worst repeat), layout probes (median), feed row-list passes,
  gather whole-history filters. These are exact; a Δ here is real.
- The **1,000 ÷ 200** block underneath is the machine-independent reading:
  ≈1 means the trigger doesn't care how much history is loaded, ≈5 means it
  scales with it.

The harness holds both chats' history (`setTrimHold`): a parked model trims
itself to a fresh-open size, which otherwise quietly turned the "1,000-row"
chats into short ones after the first switch.

## Profiling the running app (`./tools/dev perf sample`)

```sh
./tools/dev perf sample 8            # finds the running Eleven app; use it while it samples
./tools/dev perf sample 8 --pid 1234 # when several Eleven apps are running
./tools/dev perf sample --file s.txt # re-read a saved sample (--keep saves one)
```

It runs `/usr/bin/sample` and digests the call tree
(`tools/perf/sample-analyze.mjs`): the main thread's busy %, the app's
heaviest frames (inclusive), the heaviest SwiftUI / AttributeGraph frames, and
**which `PreferenceKey.reduce()`s run under SwiftUI's preference combiners**
(`DynamicPreferenceCombiner` for a `ForEach`, `PairPreferenceCombiner` for a
stack, …) — a key with a big share there is a preference being combined
across many views. SwiftUI's own keys (`HostPreferencesKey`,
`ViewRespondersKey`, `DisplayList.Key`) are always there; one of *ours*, or a
feature's (a drop or hover preference), near the top is the signal.
Sampling slows the app while it runs, so compare samples with each other, not
with a stopwatch. A notarized Release build may refuse to be sampled; a Debug
build (`./tools/dev run mac`, `./tools/dev alt`) always can.

### Worked example: how the #1572 walks were found

1. Switching between two long chats felt sticky. A `sample` during the
   switching showed the main thread ~98% busy.
2. The heaviest frames were SwiftUI's, not ours — and under its preference
   combiners two preference keys stood out:
   `RailTooltipKey.reduce` (~23% of the main thread) and
   `DropDestinationCustomConfigurationPref.reduce` (~26%). Neither has anything
   to do with the feed — which was the clue.
3. Who reads them? `RailTooltipKey` was read with `overlayPreferenceValue` at
   the window root; the drop preference belonged to an `.onDrop` on the
   container holding every pane. Both sat *above* the feeds, so each update
   combined them across every row (an eager stack lays them all out).
4. #1572 scoped both: the tooltip read moved onto the rail that publishes it;
   the drop region moved onto an empty background leaf. Those keys dropped to
   0%.
5. This harness now reproduces it on demand: put the old root read back into
   `RootWindowChrome` and `testWindowLevelModifiersDoNotWalkTheFeed` fails with
   `RailTooltipKey combined 128×`. Sampling the test host while
   `perf mac testWindowChrome` ran with that revert (a minute; `--pid` for the
   host, trimmed) shows the same signature `sample` showed in the app:

   ```
   Eleven — main thread: 25088 samples, 85% busy

   Heaviest app frames (inclusive):
      12.6%  static RailTooltipKey.reduce(value:nextValue:)
       4.1%  NativeFeedView.FeedRow.body.getter
       …
   PreferenceKey reduce() under a preference combiner (a key combined across many views):
      14.4%  HostPreferencesKey
      12.6%  RailTooltipKey
       3.0%  ViewRespondersKey
   ```

   Over the feed's VStack the tooltip walk runs under `PairPreferenceCombiner`;
   over the old `ForEach` of panes it was `DynamicPreferenceCombiner` — which
   is why the listing watches every combiner.

## What the data says about the gather theme (2026-10-04)

The question was whether the gather theme made things slower. It did — about
2–3× classic for every trigger at equal rows, and far worse in the all-rows
layout. Main-thread CPU in ms (median), Debug, MacBookPro18,3, 1,000 loaded
rows:

| trigger | classic | gather | gather + filter fix | + row hover off |
|---|---:|---:|---:|---:|
| switch (window) | 321 | 830 | 693 | 329 |
| first open (window) | 203 | 652 | 632 | 297 |
| arrival (window) | 60 | 109 | 76 | 49 |
| scroll-back widen (window) | 169 | 528 | 454 | 251 |
| text size (window) | 76 | 139 | 129 | 91 |
| keystroke (window) | 12 | 21 | 18 | 13 |
| presence publish (window) | 10 | 19 | 16 | 12 |
| switch (all rows) | 3,946 | 21,331 | 19,616 | 4,629 |
| first open (all rows) | 2,981 | 9,113 | 9,603 | 3,172 |
| arrival (all rows) | 242 | 1,019 | 970 | 260 |

- **The known suspect was real but small.** `visibleFeedMessages` re-filtered
  the whole history on every access: ~20 filters per switch, 7 per arrival.
  Fixed on this branch (answer "newest shown row" / "is this row shown" with a
  scan; build the list only for the rows): 5 per switch, 1 per arrival, and
  −16% / −30% CPU.
- **The big cost is the per-row hover region.** With gather's
  `MessageRowHover` disabled (an experiment, not a change), gather measures the
  same as classic. Each row then carries its own `NSViewRepresentable`
  tracking view (`MessageHoverRegion`, `ios/LChatCore/…/MessageHoverActions.swift`),
  so every layout commit syncs one AppKit view per laid-out row — which is why
  gather costs ~2× even on triggers that build no rows (a keystroke), and why
  in the all-rows layout it grows faster than the rows do (switch ×9.6 from
  200 to 1,000 rows, against classic's ×6). Fixed since — see below.
- The render window bounds both: with it, neither theme's costs grow with
  loaded history. In the branch's final run (`ba1bc886`, all scenarios) the
  1,000 ÷ 200 CPU ratio was 0.95–1.09 for every gather trigger and 0.88–1.14
  for classic, with rows built and layout probes ×1.00; in the all-rows
  layout the same triggers ran ×1.9–5.9 (classic) and ×2.8–8.3 (gather).

### Gather's row hover: one tracker per feed (fixed, 2026-10-04)

`MessageRowHover` no longer carries its own tracking view. Each scrolling
surface — the feed's content and the docked reply-thread pane's list — has
ONE (`MessageHoverTracker`, `ios/LChatCore/…/MessageHoverTracker.swift`);
each gather row reports its rect in that surface's content space and hears
whether it is the hovered one, so a pointer move flips two rows' `@State` and
nothing else. The action chip is built only while it shows (it was a hidden
three-button strip plus popover on every bubble row). Behaviour is meant to
be unchanged: native enter/move/exit that never takes a click, one chip per
window, the open reaction picker closing when another message takes the
hover, a scroll under a still pointer re-reading the row beneath it, nothing
in an inactive window.

Main-thread CPU ms (median), Debug, MacBookPro18,3, 1,000 loaded rows; each
pair of columns is one `perf mac` run, so classic is the same-run yardstick
(it drifted ~+15% between the two runs):

| trigger | classic | gather (before) | classic | gather (after) |
|---|---:|---:|---:|---:|
| switch (window) | 225 | 647 (×2.9) | 266 | 336 (×1.3) |
| first open (window) | 212 | 525 (×2.5) | 209 | 326 (×1.6) |
| arrival (window) | 45 | 106 (×2.3) | 68 | 63 (×0.9) |
| scroll-back widen (window) | 154 | 416 (×2.7) | 194 | 253 (×1.3) |
| text size (window) | 79 | 154 (×2.0) | 86 | 138 (×1.6) |
| keystroke (window) | 11 | 35 | 21 | 29 |
| switch (all rows) | 3,513 | 17,739 (×5.0) | 3,604 | 4,722 (×1.3) |
| first open (all rows) | 2,713 | 9,192 (×3.4) | 2,736 | 3,585 (×1.3) |
| arrival (all rows) | 233 | 763 (×3.3) | 258 | 325 (×1.3) |

After the change gather sits where the "row hover off" experiment above put
it (switch 336 vs 329, first open 326 vs 297, scroll-back 253 vs 251): the
hover is now close to free, and what remains between gather and classic is
the theme's own rendering, not its hover.

## The shared model's gates (`swift test` in `ios/LChatCore`)

The chat model (`ChatFeedModel`) and the feed-model cache are shared by the
iOS and Mac apps, so their gates live in LChatCore's own suite and cover both.
They are counts, read no clock, and each was seen to fail with the old
behaviour put back (each gate's comment records that run):

- **Publishes**: one `$messages` publish per plain live message, edit and
  reaction (the old triple-write edit published 4); none for a payload the
  fold ignores or a delete of an id that isn't loaded.
- **No re-sort, no full rollup** for a plain new message or a plain delete —
  detected with two planted markers rather than production counters: a stale
  reply count nothing would correct except the full pass, and an
  out-of-order prefix only a sort would fix. A thread reply is the positive
  control: it *does* run the full pass.
- **The cache**: asking again for the open chat's model schedules no catch-up
  (switching back from another chat does); `warm` doesn't move the "open chat",
  doesn't refresh a parked model's recency, and never evicts a used model.

```sh
cd ios/LChatCore && swift test --filter 'FoldCostGateTests|NativeFeedModelCacheGateTests'
```

The gates use DEBUG-only seams, so they vanish under `-c release` unless you
add `-Xswiftc -DDEBUG`.

What is *not* gated, deliberately: per-message cost is still **linear in
loaded rows** (the `messages` copy, one scan, and the `mainFeedItems` /
`threadListItems` walks the `messages` didSet runs on every publish) — about
0.14µs per loaded row per message on an M1 Pro, release (2026-10-04). Old and
new are both linear, so no ratio gate can tell them apart; it is small next to
the view costs above, and the history trim keeps an open thread near 200 rows.
Report-only measurement:
`env LCHAT_PERF_REPORT=1 swift test --filter FoldCostGateTests/testReportLiveFoldCPU`.

Not covered yet: ThreadStore's "publish only on a real change" (its refresh
builds its own API client, so a test can't stub it without a small production
seam), and the iOS app's UIKit feed views.

## Known costs, not yet fixed

- 🤖 **The AppKit table: what an arrival still costs.** Profiled 2026-11-05 (`sample` on the test host, live-
  fold arrivals of plain text into a 1,000-row chat). The host that measures a
  new row now becomes its cell, so its bubble is built once (about 1ms, Debug);
  the model's fold is about 0.7ms, of which the O(n) walks (`insertIsInert`,
  `mainFeedItems`, `threadListItems`) are the only part left that grows with
  history. The largest share is SwiftUI's window-level update for the publish.
  No single hot spot remains. `perf mac` arrival-live: table 30 / 34ms vs stack
  ~46–59ms (200 / 1,000 rows, Debug); switch 75 / 90ms vs ~250–280ms.
- 🤖 **AppKit estimates the height of a table row it isn't showing**, and only
  asks for the real one when the row scrolls into view. `scrollToEnd` lands,
  re-tiles (which makes the table ask for the rows now in view) and lands
  again, before anything draws. A full layout pass there instead cost most
  of an arrival's main-thread time for the same result.

- **Every mount builds each laid-out row twice**: the first pass lays rows out
  at the default `stageWidth` (368), then the measured width changes every
  `FeedRowKey`. Seeding `stageWidth` from the last measured width would halve
  switch/open row builds; the gate's `rowsPerSwitch = 2` should then drop to 1.
- **Gather is still ~1.3–1.6× classic** on the row-building triggers, with
  the hover out of the picture (above) — its own row rendering. Not yet
  profiled.
- Fixed: **gather's per-row hover region** — one tracker per feed now
  (above).
- Fixed on the way: with the reply dock taking a narrow window's whole width,
  the hidden feed column was squeezed to a zero-width frame — its ScrollView
  then laid out at its ~160pt minimum, re-wrapping every row (a one-message
  feed measured 7,064pt tall) and overlapping the dock's first 80pt. It now
  parks at full width off the leading edge (`RevealedFeedTests`).
- **Debug only.** `perf mac` measures the Debug build the test host needs;
  Release is typically several times faster, so read the numbers relatively.
- `FeedScaleTests` (the earlier scale measurements, `TEST_RUNNER_FEEDSCALE=1`)
  still exists for its eager-vs-lazy-stack comparison; `perf mac` is the tool
  to reach for first.

## The web app

Native has signposts, a slow-event ledger and MetricKit (docs/native-perf.md).
Until October 2026 the web app had nothing: a slow chat switch on a real space
left no trace. Two pieces fix that.

### In the app: `web/static/perf.js` (always on)

The web twin of `Perf.swift`. Spans around the seams that hurt, each a User
Timing measure (`lchat:<name>`: a DevTools Performance recording shows them on
the Timings track) plus an entry in an in-memory ring for this page load. A
long-frame watcher records any frame that blocks the main thread for 200ms or
more as `main.longframe`, attributed to the script function that ran longest
(Long Animation Frames, Chromium). Safari and Firefox get a heartbeat watchdog
instead (`main.hang`). Nothing leaves the device. Entries carry a name,
durations, and at most a count or a code location: never content, names, ids
or keys.

| Span | Where | Budget |
|---|---|---|
| `thread.open` | `openThread` click → the frame that shows the chat. `detail` = the path: `restore` (parked pane re-attached), `store` (local cache), `network` (first fetch), `companion`; phases `stash · chrome · seed · store · fetch · fold · render · paint` | 300ms |
| `boot.firstChat` | navigation start → the first chat painted | 2500ms |
| `main.longframe` / `main.hang` | any ≥200ms main-thread block | — |

**Reading it on a real space** (the case it exists for). Do the slow thing,
then in the browser console:

```js
lchatPerf.report()               // per-span count / p50 / p95 / max + the slowest entries' phases
lchatPerf.recent("thread.open")  // the raw entries
lchatPerf.enable()               // also keep over-budget entries across reloads (localStorage)
lchatPerf.log()                  // …and read them back; lchatPerf.enable(false) to stop
```

The phase breakdown says which step is slow (a fat `render` is DOM work in
`apps/chat.js`; a fat `fetch` is the network; a fat `paint` is style and
layout, which is where a theme's CSS shows up). The long frames name the
function. The ledger only persists after `enable()`, the same consent gate as
the native ledger in Release builds.

### On a PR: `./tools/dev perf web`

`tools/perf/web-switch.mjs` builds `./lchat`, starts a throwaway server on a
temp DB, and seeds a space through the real protocol: 12 members with
encrypted profile photos and 6 group chats of 300 messages. It signs headless
Chromium in, then for each theme times a cold reload and three rounds of
switching through every chat. It prints the bench's own click → painted
timings, the worst long frame, how many `/api/blob` downloads boot and the
switches made, and the app's own `thread.open` spans by path and phase (the
same entries a real device records).

```sh
./tools/dev perf web                                    # classic + gather
./tools/dev perf web --themes gather --messages 1000 --rounds 5
```

Playwright must be importable (`npm i --no-save playwright`, or
`LCHAT_PLAYWRIGHT=<path to its index.mjs>`). Timings compare only on one
machine. The download counts compare anywhere.

### What it found first (2026-10-26)

**Photos were downloaded once per sender header, not once per photo.** Gather
(#1530) builds a header with an avatar for every sender run, in *every* theme,
so that switching themes updates history without a re-render. `avatarFor`
cached the decrypted photo only after its download finished, so a chat's first
paint asked for the same few photos dozens of times and every request made its
own download and decrypt. The bench measured 52 boot downloads for 12 photos.
On a real space with long history the count grows with the number of sender
runs. `avatars.js` now shares one in-flight load per photo: 12 downloads for 12
photos.

On the bench's synthetic space no switch is slow: about 12ms (classic) and
27ms (gather) to restore a parked chat, and about 65ms for a first open from
the network. Gather's restore costs about 2× classic, nearly all of it in
`render` and `paint`. A real space that is slower than that is the case the
in-app spans are for.

### Chats that once ran an app re-read their whole backlog (fixed 2026-10-26)

On team, the in-app spans showed the time going to `seed`: 1,738ms of a
1,816ms switch, with 534ms and 161ms on others. `seedAppState` loads the chat's
encrypted app snapshot and folds every message newer than its horizon, in pages
of 200 up to 4,000, before the chat renders. The horizon only moved when an
*app* event (a poll, a to-do) folded, and plain chat messages never moved it. So
in any chat that had used an app once, every first visit in a session
re-fetched and re-decrypted every message since that app event, and the cost
grew with each message.

`apps.js` `markScanned` now moves the horizon to the end of what the catch-up
read, whether or not it found app events. The next snapshot save (debounced, 3s)
anchors there. The scan is contiguous from the old horizon and folds are
deterministic, so that's exact. It only advances on a real backlog (≥100
messages read), so a busy chat doesn't write a snapshot on every open. The
snapshot is shared, so the first member to read a backlog pays once and everyone
else starts from the new horizon. Native doesn't walk the backlog (it folds only
its loaded window over the snapshot), so it needed no change.

`perf web` now reproduces it. Each chat gets a stale app snapshot at its first
message, and a second session (reload after the save debounce) visits every
chat again. With `--threads 3 --messages 2000 --latency 40`, median ms:

| | first session | next session | next session's `seed` |
|---|---:|---:|---:|
| before | 2,468 | 2,122 | 2,040 |
| after | 2,238 | 307–674 | 278–470 |

The first visit to a long backlog still pays once. Rendering the chat before
the catch-up instead of after it would remove that too, and would be the next
step if it still shows up in `lchatPerf.report()`.

**Also seen, not yet chased:** 225–350ms long frames attributed to
`IDBTransaction.oncomplete` in `store.js` (the local message store), during
switching on the bench.

