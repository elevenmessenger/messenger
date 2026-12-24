# 🤖 Breaking home.js into modules — the plan

`home/web/static/home.js` (the home server's page: sign-in doors, the
vault, devices, phrase sign-in, the spaces list, billing and archive) was
1,364 lines in July 2026 and is 6,766 now, with 192 top-level functions in one
file. This is the ladder for splitting it, using the same method that took
`shell.js` from ~12,000 lines to ~7,800 (`docs/shell-modules.md`), plus two
things that method lacked:

- **A ceiling.** `tools/file-budgets.mjs` freezes `home.js` at its current
  size and fails CI if it grows, so the split can't be undone by the next
  feature. After each slice, `node tools/file-budgets.mjs --tighten` lowers
  the budget to the new size.
- **One DOM helper.** Extracted code builds DOM with `h()` from
  `home/web/static/dom.js` (the byte-identical copy of `web/static/dom.js`).
  The move itself stays verbatim; converting a module's `createElement`
  chains to `h()` is a separate follow-up commit in the same PR, so a reviewer
  can tell moving from rewriting.

## The seam: `homestate.js`

home.js has 80 top-level `let`s. Measured (2026-12-03, a scope-blind scan of
which `// ---- section ----` each reference falls in):

- **31 are section-local.** They move with their section and need nothing.
- **10 are read across sections but written only in their own.** Their
  module exports them, and readers import the live binding.
- **~38 are written outside the section that declares them.** These are
  the seam.

Most of the ~38 come from three patterns, and each has a cheaper fix than a
setter:

1. **Sign-out resets everyone's state.** `sign out` assigns `armedDevice`,
   `anchors`, `pendingIntent`, `sealedInfo`, `archiving`, … directly.
   Instead each module exports `reset()`, and sign-out calls them. That's
   one import per module, not one setter per variable.
2. **Sibling sections that belong in one module.** The phrase sections
   (`phrase sign-in`, `F: the sealed card`, `the confirm step's phrase
   rung`, `B/C: making a phrase`, `G: the phrase in Ways to unlock`) write
   each other's state. They're one module, so those writes become internal.
   The same goes for the sign-in-methods sections (`pendingIntent`,
   `combine`, `passkeyAddBegin`).
3. **Boot and link-derived flags.** These are parsed from the URL or `/api`
   at load and later updated by the spaces/billing code: `spacesEnabled`,
   `provisioned`, `billingEnabled`, `billingTiers`, `upgradedHost`,
   `upgradeLinkHost`, `tierLink`, `bandLink`, `claimLinkHost/Name`,
   `makePhraseLink`, `paidCreateSession/Region`, `join*`. They sit under the
   misnamed `tiny DOM helpers` section today. They, together with the session
   bindings (`state`, `vault`, `dekKey`, `device`), are what
   `homestate.js` owns, with one assignment-only setter each, exactly like
   `shellstate.js`. State only, never behaviour.

Behaviour goes the other way through **`homeverbs.js`**, the `shellverbs.js`
pattern: an empty registry that home.js fills right after its imports, so a
split-out module calls `verbs.showVault()` without importing home.js (no
cycle). When a verb's code moves to its own module, its entry moves with it.

## The ladder

Leaf-first. Each slice is a module of roughly 300–700 lines, never over 1,000.

| # | Module | Sections | ≈ lines |
|---|---|---|---|
| 1 | `homestate.js` | session state + the boot/link flags | 250 |
| 2 | `homearchive.js` | archive: list, unarchive, permanent delete (lazy) | 380 |
| 3 | `homespaces.js` | spaces list; archive: undo banner + entry point; drag to reorder | 590 |
| 4 | `homebilling.js` | upgrade a space; keep (claim) a demo space; create a new space; the pay-first claim; create-screen navigation | 640 |
| 5 | `homephrase.js` | the five phrase sections | 560 |
| 6 | `homedevices.js` | your devices; approve from a device you already use | 610 |
| 7 | `homemethods.js` + `homeaddmethod.js` + `homecombine.js` | sign-in options, method labels, the confirm step / the add steps / combine your accounts | 810 + 220 + 370 |
| 8 | `homedoors.js` | sign in; the card algorithm; create a sign-in; Apple + email anchors; OIDC doors; the all-ways step | 920 |
| 9 | `homeinvites.js` | sign-in-first invites | 400 |
| 10 | `wire()` in each module + `homereturns.js` | each module's own listeners; the sign-in return legs | 130 |

What stays in `home.js`: the blob save, sign out, the account menu and the
boot wiring, about 700 lines (918 in the end; slice 10). Slice 7 was over budget as one module; the
add steps split off rather than the method labels, because the labels and
the options list call each other at every turn while the add steps hang off
the side.

## Performance and memory: what the split buys

Every home page load today fetches, parses and runs about **472 KB** of
unminified JS up front: `home.js` plus its 16 static imports, whether the
visitor is signing in, managing devices or deleting a space. Splitting by
surface makes most of that optional:

- **Lazy-load rarely used surfaces.** Modules for screens most visits never
  open (archive and permanent delete, billing/upgrade/claim, combine your
  accounts, approvals, making a phrase) load with dynamic `import()` the first
  time their screen opens, not at boot. Boot keeps the session, the doors,
  the spaces list and wiring. Still no build step: `import()` is plain ES.
  Each slice says whether its module is eager or lazy, and why.
- **`reset()` frees what it started.** home.js starts 20 timers and adds 154
  listeners but has only 21 clears/removals. A module's `reset()`, which
  sign-out calls, clears its timers, removes its document-level listeners
  and drops its references to decrypted vault data, so a signed-out tab
  doesn't keep them alive. Element-level listeners go away with their
  elements and need nothing.
- **Measure, don't assume.** Before slice 1, record a baseline on the dev
  home server: JS bytes transferred and script evaluation time for a cold
  signed-out load and a signed-in load (DevTools Performance panel, or the
  `PerformanceResourceTiming` entries), plus heap size after sign-in → sign-out.
  Each lazy-loading slice re-measures and puts both numbers in its PR.

### 🤖 After the ladder: the cold-load diet (2026-12-03)

The per-slice numbers above summed only `.js` files, so they missed the two
`.mjs` vendor modules every cold load also fetched: the EFF phrase word list
(102 KB decoded) and the Ed25519 library (25 KB). Neither is needed unless
someone makes a phrase or signs in with one. Now:

- `phrasewords.js` loads the word list on demand (`loadWordList()`, which
  `startPhrase` starts early and `openPhraseMake` awaits). `randomWord`
  throws rather than draw before it has loaded, and a list that isn't
  exactly 7,776 words is refused.
- `phrase.js` imports Ed25519 inside the two async functions that sign.
- The 64 px brand mark and join photo use `icon-192.png` (23 KB, enough for
  3× screens) instead of `icon-512.png` (108 KB).

Cold signed-out load, median of 5 (`.js` and `.mjs` counted): 33 scripts,
623 KB decoded JS → 31 scripts, 498 KB (−20%); the image 108 KB → 23 KB.
Script time (~23 ms) and heap (~2–2.5 MB) are within run-to-run noise.

### 🤖 modulepreload

home.js's static imports chain ten modules deep (home.js → homereturns →
homedoors → homecombine → homemethods → homedevices → homephrase →
phrasecard → phrasewords → phrase → crypto). A browser only learns about
each level after fetching the one above it, so a cold load paid about one
round trip per level. `index.html` now lists every module in that static
graph as `<link rel="modulepreload">`, so they download in parallel.

Time to the composed card with 150 ms added latency (headless Chromium,
1.5 MB/s): ~885 ms → ~640 ms (−28%). The list is hand-kept;
`test/home-preload.test.mjs` walks the real import graph and fails, printing
the exact lines to add or drop, whenever the two differ. Modules loaded only
by `import()` (the archive screen, the word list, Ed25519) stay off the list
so they stay lazy.

### 🤖 Versioned static URLs

Preloading fixed the first visit. On every later visit the browser still
asked "still this?" for each of the 31 modules, because `/static/` is
`no-cache`. Home now also serves its static tree under `/v/<tree hash>/` as
`immutable`, and the page gets an import map that sends `/static/` imports
there (`home/static.go`, the messenger's scheme from #1758). The map is an
inline script, so it is added at boot before `inlineScriptHashes` reads the
page, and the CSP allows it by hash. Import maps don't apply to
modulepreload hrefs, which are plain URLs, so those are rewritten to the
versioned prefix too; without that, each module would download twice. The
source `index.html` keeps `/static/` hrefs, so `home-preload.test.mjs` is
unchanged.

## Rules for a slice

1. **Delete before moving.** Remove dead code in the section first.
2. **Move verbatim.** Imports are added to the new module, and the moved
   code is otherwise byte-identical. `h()` conversion is a second commit.
3. **Static reference check.** Extend `test/module-refs.test.mjs` (or add a
   home twin) so every new module is scanned for identifiers it uses but
   neither declares nor imports. The shell ladder's one runtime break came
   from that class (2026-07-15).
4. **Verify before the next slice.** home is a singleton service, so a
   slice is checked on the **dev home server**, not a canary. The PR lists
   the flows it touched and the check covers each, signed in and signed
   out, on desktop and a phone-sized viewport.
5. **Ratchet.** Run `node tools/file-budgets.mjs --tighten` and commit the
   lower budget in the same PR.
6. **Record it.** Add one line per new module to AGENTS.md's frontend
   module list, and tick the slice off here.

## Status

Baseline (2026-12-03, dev home server, cold signed-out load of `/`, median of
5 in headless Chromium): 21 scripts, 592 KB decoded JS, 52 ms script
evaluation, 2.2 MB JS heap. (Dev serves JS uncompressed; production's edge
gzips, so compare decoded sizes.) A reload re-downloaded all 592 KB until
#1729 added ETags.


- [x] 1 `homestate.js` — 23 bindings + 4 constants/helpers moved, 66 writes now go
  through setters; home.js 6,766 → 6,597 lines
- [x] 2 `homearchive.js` — the archive screen, lazy-loaded on first open (17 KB
  off every boot), plus `homeverbs.js`; `loginBegin` joined homestate.js.
  The "archive: undo banner + entry point" section turned out to be mostly
  the spaces list's row rendering, so it moves with slice 3. home.js
  6,597 → 6,262 lines. Cold load after slices 1+2: 23 scripts, 582 KB decoded
  (−10 KB), 50 ms script; heap 2.1–2.5 MB across 5 runs, the same as baseline
- [x] 3 `homespaces.js` — the list, its rows, archive Undo + entry point, drag
  reorder. showVault itself stays in home.js: it orchestrates the whole
  signed-in screen (other screens, deep links, claims), so its list block
  moved as `renderSpaceList()` instead. Eight more verbs. home.js 6,262 →
  5,816 lines. Cold load: 24 scripts, 584 KB, 48 ms (eager, as expected)
- [x] 4 `homebilling.js` — upgrade, claim, create, the pay-first claim,
  create-screen navigation. Eager for now: tierName, pendingCreateMarker and
  the two deep-link consumers run on every list render, so lazy needs sync
  stubs first (a follow-up). The module-refs scanner now strips comments and
  strings in one pass (a "https://" string used to read as a comment) and
  scans home.js too. home.js 5,816 → 5,176 lines
- [x] 5 `homephrase.js` — the five phrase sections. Eager (the phrase door
  can be the card's primary door). Sign-out's phrase lines became its
  `reset()`; `anchors`, `pendingIntent`, `passkeyFlavour` and
  `METHOD_SCREENS` joined homestate.js (written from both sides). home.js
  5,176 → 4,623 lines. Cold load: scripts 26, 590 KB decoded, 58 ms script, 2.4 MB heap
- [x] 6 `homedevices.js` — your devices (rows, removal, the approval-push
  toggle, the sign-out guard and unlock nudge) and both halves of approve
  from a device. Eager (showVault checks the approver inbox on every list
  render). Sign-out's lines became its `reset(removed)`; `livePasskeys`
  joined homestate.js (written by the anchors listing, read by the sole-unlock
  guards). 34 imports left dead by slices 5 and 6 removed. home.js 4,623 →
  4,010 lines. Cold load (median of 5): 25 scripts, 468 KB decoded JS, 21 ms
  script, 2.1 MB heap. The script time drop is mostly #1741 (the boot
  scene's puff sprites filled the whole canvas per blob: 32 ms → 8 ms)
- [x] 7 `homemethods.js` (sign-in options, method labels, the confirm step),
  `homeaddmethod.js` (the add steps), `homecombine.js` (combine your
  accounts). Eager. One direction only: the add steps and combine import
  from homemethods.js and the add steps from homecombine.js; everything
  back goes through `verbs`. `combine` and `passkeyAddBegin` joined
  homestate.js (written from several modules), and so did the door table
  (`DOORS`, `OIDC_WEB`), which the doors in home.js and these modules both
  read. home.js 4,010 → 2,572 lines. Cold load: 28 scripts, 475 KB, 21 ms
  script, 2.2 MB heap (three more modules cost no measurable script time)
- [x] 8 `homedoors.js` — signing in and the signed-out card: the card
  algorithm, "Create your sign-in", the Apple and email anchors, the OIDC
  web doors, the all-ways step, and the landing helpers every door ends in.
  Eager (the signed-out card paints from it). `registerBegin` joined
  homestate.js beside `loginBegin`. Eleven more imports in home.js went dead
  and are removed. home.js 2,572 → 1,717 lines
- [x] 9 `homeinvites.js` — sign-in-first invites: the join card, its "…"
  menu and steps, the other-tab switch, the name step, the join's key step,
  and the trip back (`joinContext` through `consumeJoinReturn`, which moved
  with it so the steps call it directly). Eager (an invite's card paints
  from it). `joinMenuPointerOpen` gained a setter (the wiring writes it);
  `onSignInError` became a function declaration so it can be a verb. 21
  imports in home.js went dead and are removed. home.js 1,717 → 1,254
  lines, over the ~700 estimate: the boot wiring alone is about 500 of
  them, the device-held key about 180, showVault and the list around it
  about 150. home.js stays in `tools/file-budgets.json` until a follow-up
  takes it under 1,000 (the obvious seam: each module's wiring moves into
  that module as a `wire()` it exports)
- [x] 10 `wire()` in each module, and `homereturns.js` — every split-out
  module attaches its own listeners in an exported `wire()`, moved verbatim
  from home.js's wiring section; home.js calls them where the lines used to
  sit, so registration order is unchanged. The sign-in return legs
  (#siwa=, #oidc=, #oauth=, #email=) moved into `homereturns.js`
  (`bootReturnLegs()`, true when one claimed the boot) rather than
  homedoors.js, which would have gone over 1,000 lines. `onSignInError`
  moved to homedoors.js. home.js 1,254 → 918 lines and out of
  `tools/file-budgets.json`: the ladder is done. What stays in home.js is
  the session plumbing (blob save, the device-held key, sign out), the
  account menu, showVault, and the boot sequence

🤖 Added since the ladder: `wayin.js` (eager, pure, 5 KB: `showVault` asks it on
every render) and `homewayin.js` with `lockoutcopy.js` (lazy: the sign-up step's
screens and words, fetched only when a second way in is owed). In the same shape,
`lockedout.js` (eager, pure) and `homelockedout.js` (lazy: "I don't have another
device" and Start fresh, fetched on the first tap). `passkeyentry.js` (pure) and
`homepasskeyentry.js` are both eager: `showVault` calls the second on every render.
`homekeyfix.js` ("Fix this" on a key that only signs in) is lazy.
