# 🤖 Force the full boot scene on a cache-cold first boot — design

**Date:** 2026-08-05 · **Status:** approved by Paul · **Scope:** web only
(`web/static/bootscene.js`)

## What changes

The boot-loading cover assembles in stages (`web/static/bootscene.js`) — bare
spinner → brand fade-in → quote → smoke/lights → BTTF "slam to eleven" punch —
each stage gated on elapsed time, and only shown at all if the real boot is
still loading once its gate is reached. That's deliberate: a quote or the
smoke yanked away mid-fade is worse than no quote (`changelog/2026-07-13-
staged-boot-loader.md`). But it means a cache-cold ("very first") boot on a
fast connection can resolve before the smoke's ~4.55s gate, and the member
never sees the scene at all. This forces the full sequence to always play on
a cache-cold boot, while leaving every other boot (cache-warm, reduced motion)
exactly as it behaves today.

**"Very first boot" = cache-cold**, i.e. `hydrateFromCache()` found no usable
local snapshot (`shell.js`'s `painted` boolean). **Reduced motion is exempt**
— those boots keep today's adaptive plain-fade exit; no forced theatre.

## 1. No new signal needed

`startBootScene()` (`bootscene.js`) has exactly one call site:
`shell.js`'s `boot()` — `if (!painted) startBootScene()`. So the full canvas
scene (`scene`, as opposed to the lightweight brand-only `chrome` ticker) only
ever exists on a cache-cold boot already. "Force the full scene" is therefore
fully derivable inside `bootscene.js` as `S === scene && !S.reduced` — no flag
needs to cross the shell.js/bootscene.js boundary, and `shell.js` is
untouched.

## 2. The mechanic

Stages open only while `S.phase === "climb"`, gated on elapsed time since
`S.t0`: `brandAt` at `t0+500ms` (`STAGE_BRAND`), `qStart` once the brand's had
its fade + dwell (`+850ms`, `BRAND_FADE+BRAND_DWELL`), `sceneAt` once the
quote's had its minimum read (`+3200ms`, `MIN_READ`) — `t0+4550ms` in the
worst case. `finishBootScene()` currently short-circuits to a plain fade the
instant it's called with `sceneAt` still `null`; that short-circuit is the
skip.

The fix lives entirely in that branch: when forced (`S === scene &&
!S.reduced`) and `sceneAt` is still `null`, schedule whichever of
`brandAt` / `qStart` / `sceneAt` haven't opened yet at their **natural
`t0`-relative offsets** — never compressed, never delayed past what an
organic boot would have shown — then fall through into the *existing,
unmodified* armed-finale path (quote-read wait → smoke fade-in → BTTF punch →
hold → bow).

**Why this can't schedule into the past:** if a field is still `null` at call
time, its natural gate can't have fired yet — the scene's own `rAF` tick runs
continuously regardless of when `finishBootScene()` is called, so a gate that
had already elapsed would have already set the field. So every timestamp this
synthesizes is guaranteed to still be ahead of `now`.

**Why no new animation code is needed:** the per-frame opacity math
(`stepCover`) already computes `(now - stageAt) / fadeMs` every frame and
relies on negative-age clamping to render "not yet" as invisible —
`quoteOpacity`'s explicit `age < 0 → 0`, and CSS's own clamp for the brand/
canvas opacity styles. Scheduling a future timestamp and letting existing
per-frame code catch up to it is exactly how an organic slow boot already
behaves; this reuses that path instead of adding a new one.

**Worst case:** a boot that resolves the instant `startBootScene()` runs
still gets the full reveal, bounded at the same ceiling the slowest organic
boot already earns today: ~6.36s from `t0` to exit (`STAGE_BRAND` +
`BRAND_FADE+BRAND_DWELL` + `MIN_READ` + `SCENE_FADE` + `PUNCH+HOLD+BOW+REST`).
No new cap is needed — it's bounded by the existing tuned constants.

## 3. Components & data flow

- `finishBootScene()`: extend the `S.sceneAt == null` branch. When forced,
  synthesize the missing timestamps first; only take the plain-exit path when
  *not* forced (unchanged today: reduced motion, or the defensive
  `S !== scene` case).
- Pull the synthesis into a small pure helper (e.g. `forceSceneTimestamps(S,
  now)` → `{ brandAt, qStart, sceneAt }`), alongside the file's other pure,
  Node-tested helpers (`coverWait`, `finishWait`), per CLAUDE.md's "pull pure
  logic into a testable module" convention.
- No changes to `stepChoreo`, `stepCover`, `stepQuotes`, `startBootScene()`,
  or `shell.js` — they already do the right thing once the fields are set.

## 4. Edge cases

- **Reduced motion:** unchanged — still takes the plain-exit path (per
  Paul's earlier answer: no forced theatre for reduced-motion members).
- **Chrome-only (`scene` never created):** unchanged plain-exit. Can't
  happen today given the single call site to `startBootScene()`, but the
  `S === scene` check keeps this safe if that ever changes.
- **Repeat calls to `finishBootScene()`:** already idempotent via the
  top-of-function phase check (`if (S.phase !== "climb") return …`) —
  unaffected; the synthesis only ever runs once, on the call that actually
  transitions the phase.
- **Quote library still mid-fetch when the quote is dealt early:** uses
  whatever `LIB` is currently loaded (starter deck or the fetched full
  library, whichever's landed) — identical to the organic path today.

## 5. Testing

- New Node test(s) in `test/bootscene.test.mjs` for the extracted helper:
  never schedules a timestamp at or before `now`, preserves the natural
  `t0`-relative spacing between stages, and the resulting worst-case total
  wait is bounded at the existing ~6.36s ceiling.
- `node --check web/static/bootscene.js` (JS isn't run by the Go/Node test
  suites otherwise).
- Manual verification on a fresh per-session canary (`CLAUDE.local.md`:
  live-canary preference) with local storage cleared, confirming the full
  brand → quote → smoke → punch sequence now always plays on a cache-cold
  boot even over a fast connection, and that a second (cache-warm) boot in
  the same browser still behaves exactly as today.

## Out of scope (stated)

- Native (iOS/Mac): no equivalent exists — `bootscene.js` is a web-only
  loading-cover concept, not part of the cross-platform chat event contract,
  so this doesn't trigger CLAUDE.md's "ships to web and native" rule.
- Any change to the staged-cover design for cache-warm boots, or to the
  reduced-motion path.
