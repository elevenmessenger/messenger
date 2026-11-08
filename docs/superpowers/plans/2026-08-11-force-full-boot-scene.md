# Force the full boot scene on a cache-cold first boot — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make a member's very first (cache-cold) boot always play the full
smoke/lights/BTTF-punch boot scene, instead of it being skipped when the real
app load finishes before the scene's natural stage gates.

**Architecture:** `web/static/bootscene.js`'s `finishBootScene()` currently
short-circuits to a plain fade the instant it's called with `S.sceneAt` still
`null`. Add a small pure helper, `forceSceneTimestamps(S)`, that synthesizes
whichever of `brandAt` / `qStart` / `sceneAt` haven't naturally opened yet, at
their natural `t0`-relative offsets. Call it from `finishBootScene()` only
when forced (`S === scene && !S.reduced`) and `S.sceneAt` is still `null`,
immediately before the existing `if (S.sceneAt == null || S.reduced)` branch —
so a forced call always falls through into the armed-finale path instead of
the plain exit. No other function changes; the existing per-frame opacity math
already renders "not yet arrived" as invisible (negative-age clamping), so a
future-dated timestamp animates in correctly with zero new animation code.

**Tech Stack:** Vanilla ES module (`web/static/bootscene.js`, no build step),
Node's built-in test runner style used by this repo's `test/*.test.mjs` files
(plain `assert`, no framework), `./deploy/ops` for canary-based manual
verification.

## Global Constraints

- Web only — `bootscene.js` has no native counterpart; this does not trigger
  CLAUDE.md's "ships to web and native" rule (stated explicitly in the spec's
  Out of scope).
- No change to `stepChoreo`, `stepCover`, `stepQuotes`, `startBootScene()`, or
  `shell.js` — the spec requires the fix to live entirely inside
  `finishBootScene()` plus one new pure helper.
- Reduced-motion boots are exempt — they keep today's adaptive plain-fade
  exit; never force the theatre.
- New pure logic goes in a testable module per CLAUDE.md's "pull pure logic
  into a testable module" convention — alongside `bootscene.js`'s existing
  pure, Node-tested helpers (`coverWait`, `finishWait`, `quoteOpacity`), not
  buried in DOM code.
- `node --check web/static/bootscene.js` after every edit to that file (JS
  isn't run by the Go/Node test suites otherwise).
- User-visible web change → changelog entry in `changelog/<date>-<slug>.md`,
  written for members (not developers), 🤖-marked (new AI-written prose).
- Manual verification rides a per-session live canary
  (`./deploy/ops canary create|deploy|destroy <slug>`, dev-mesh default) per
  the developer's recorded `CLAUDE.local.md` preference — never a hand-run
  local server.
- Commits: prefix by area (`web:`, `docs:`); end commit messages with
  `Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>`.

---

## File Structure

- **Modify `web/static/bootscene.js`**
  - Add `forceSceneTimestamps(S)` — a new pure, exported helper — right after
    the existing `coverWait` (around line 86), alongside its sibling pure
    helpers.
  - Modify `finishBootScene()` (currently lines 467–490) to call it when
    forced.
- **Modify `test/bootscene.test.mjs`** — import and test the new helper.
  Nothing else in this file changes.
- **Create `changelog/2026-08-11-force-full-boot-scene.md`** — one user-facing
  note, per CLAUDE.md's one-file-per-change convention.

No other files change. `shell.js` needs no changes: `startBootScene()` has
exactly one call site (`shell.js`'s `if (!painted) startBootScene()`), so the
full `scene` object already only ever exists on a cache-cold boot — "force"
is fully derivable inside `bootscene.js` with no new signal crossing the
shell.js/bootscene.js boundary.

---

### Task 1: `forceSceneTimestamps` pure helper + tests

**Files:**
- Modify: `web/static/bootscene.js:60-86` (insert new function after
  `coverWait`)
- Test: `test/bootscene.test.mjs`

**Interfaces:**
- Produces: `export function forceSceneTimestamps(S)` where `S` is an object
  with number fields `t0`, and nullable number fields `brandAt`, `qStart`,
  `sceneAt`. Returns `{ brandAt, qStart, sceneAt }` (all numbers, never
  `null`) — the resolved values to assign back onto the caller's state object.
  Already-set fields pass through unchanged; `null` fields are synthesized at
  their natural `t0`-relative offset, chained off whichever value (real or
  just-synthesized) precedes them. Consumed by Task 2's `finishBootScene()`.

- [ ] **Step 1: Add the import and write the failing tests**

Edit `test/bootscene.test.mjs` line 5 — add `forceSceneTimestamps` to the
import list:

```js
import { BANDS, bandLight, quoteOpacity, finishWait, coverWait, validQuoteLib, forceSceneTimestamps } from "../web/static/bootscene.js";
```

Then append these tests before the final `process.exit(failures ? 1 : 0);`
line:

```js
test("forceSceneTimestamps: nothing entered — schedules all three at their natural t0-relative offsets", () => {
  const t0 = 100000;
  const t = forceSceneTimestamps({ t0, brandAt: null, qStart: null, sceneAt: null });
  assert.equal(t.brandAt, t0 + 500, "brand at STAGE_BRAND");
  assert.equal(t.qStart, t0 + 500 + 350 + 500, "quote once the brand's fade+dwell would be spent");
  assert.equal(t.sceneAt, t0 + 500 + 350 + 500 + 2200 + 1000, "scene once the quote's min read would be spent");
  assert.equal(t.sceneAt - t0, 4550, "worst-case offset to the smoke's stage matches the organic gate");
});

test("forceSceneTimestamps: brand already entered — passes it through, chains the rest off it", () => {
  const t0 = 100000,
    brandAt = 100200; // a real tick can land anywhere at/after its own gate
  const t = forceSceneTimestamps({ t0, brandAt, qStart: null, sceneAt: null });
  assert.equal(t.brandAt, brandAt, "an already-entered stage is never rescheduled");
  assert.equal(t.qStart, brandAt + 350 + 500);
  assert.equal(t.sceneAt, brandAt + 350 + 500 + 2200 + 1000);
});

test("forceSceneTimestamps: brand and quote already entered — only sceneAt is synthesized", () => {
  const t0 = 0,
    brandAt = 500,
    qStart = 1400;
  const t = forceSceneTimestamps({ t0, brandAt, qStart, sceneAt: null });
  assert.equal(t.brandAt, brandAt, "unchanged");
  assert.equal(t.qStart, qStart, "unchanged");
  assert.equal(t.sceneAt, qStart + 2200 + 1000);
});

test("forceSceneTimestamps: every synthesized timestamp lands strictly after any now that could have triggered it", () => {
  // finishBootScene only calls this while S.sceneAt is still null, which per
  // the staged-cover invariant means every still-open stage's natural gate
  // hasn't fired yet (the scene's rAF tick runs continuously, so an elapsed
  // gate would already have set the field) — so `now` must be strictly
  // before whichever offsets this synthesizes. Sweep the boundary.
  const t0 = 0;
  const t = forceSceneTimestamps({ t0, brandAt: null, qStart: null, sceneAt: null });
  for (const now of [0, 1, 250, 499]) {
    assert.ok(t.brandAt > now, `brandAt must be ahead of now=${now}`);
    assert.ok(t.qStart > now);
    assert.ok(t.sceneAt > now);
  }
});

test("forceSceneTimestamps: worst-case total to full exit matches the organic ceiling (~6.36s)", () => {
  const t = forceSceneTimestamps({ t0: 0, brandAt: null, qStart: null, sceneAt: null });
  const SCENE_FADE = 700,
    PUNCH = 190,
    HOLD = 400,
    BOW = 380,
    REST = 140;
  const total = t.sceneAt + SCENE_FADE + PUNCH + HOLD + BOW + REST;
  assert.equal(total, 6360, "bounded by the existing tuned constants — no new cap needed");
});
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `node test/bootscene.test.mjs`
Expected: a `SyntaxError`/`TypeError` about `forceSceneTimestamps` not being
exported (or `is not a function`), and the new `FAIL` lines — the function
doesn't exist yet.

- [ ] **Step 3: Implement the helper**

In `web/static/bootscene.js`, insert immediately after `coverWait` (after the
line `}` that closes it, currently line 86, before the `// ---- the quotes
----` comment):

```js

// Forces the still-unopened stages to their natural t0-relative offsets, so a
// cache-cold boot that resolves before the smoke's gate still gets the full
// reveal — never compressed, never delayed past what an organic boot would
// have shown — instead of the plain-fade exit. Already-opened stages pass
// through unchanged; sceneAt always chains off the (possibly just-
// synthesized) qStart, which chains off the (possibly just-synthesized)
// brandAt. Relies on STAGE_BRAND/BRAND_FADE/BRAND_DWELL/MIN_READ, defined
// further down the file — safe, since this only runs once those are
// initialized (same pattern coverWait already uses with MIN_READ).
export function forceSceneTimestamps(S) {
  const brandAt = S.brandAt != null ? S.brandAt : S.t0 + STAGE_BRAND;
  const qStart = S.qStart != null ? S.qStart : brandAt + BRAND_FADE + BRAND_DWELL;
  const sceneAt = S.sceneAt != null ? S.sceneAt : qStart + MIN_READ;
  return { brandAt, qStart, sceneAt };
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `node test/bootscene.test.mjs`
Expected: every `PASS` line, process exits 0.

- [ ] **Step 5: Syntax-check the whole file**

Run: `node --check web/static/bootscene.js`
Expected: no output (success).

- [ ] **Step 6: Commit**

```bash
git add web/static/bootscene.js test/bootscene.test.mjs
git commit -m "$(cat <<'EOF'
web: add forceSceneTimestamps, a pure helper for the boot scene's force path

Synthesizes whichever staged-cover timestamps (brand/quote/scene) haven't
naturally opened yet, at their natural t0-relative offsets, so a forthcoming
change to finishBootScene() can force the full reveal on a cache-cold first
boot. No caller wired up yet.

Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>
EOF
)"
```

---

### Task 2: Wire the force into `finishBootScene()`

**Files:**
- Modify: `web/static/bootscene.js:467-490` (`finishBootScene`)

**Interfaces:**
- Consumes: `forceSceneTimestamps(S)` from Task 1 — `{ brandAt, qStart,
  sceneAt }`, all numbers.
- Consumes (existing, unchanged): module-scope `scene` (the live scene object
  set by `startBootScene()`, `null` otherwise), `coverWait(brandAgeMs,
  quoteAgeMs)`, `finishWait(quoteAgeMs, minReadMs)`, and the constants
  `MIN_READ`, `SCENE_FADE`, `PUNCH`, `HOLD`, `BOW`, `REST`.
- Produces: no change to `finishBootScene()`'s exported signature or return
  type (still `number`, the ms the caller must hold the cover) — only its
  internal behavior changes for the forced case.

- [ ] **Step 1: Edit `finishBootScene()`**

Current code (lines 467-490):

```js
export function finishBootScene() {
  const S = scene || chrome;
  if (!S) return 0; // boot paths that never posed the cover just fade
  const now = performance.now();
  if (S.phase !== "climb") return Math.max(0, Math.round((S.exitAt || 0) - now));
  const brandAge = S.brandAt == null ? null : now - S.brandAt;
  const quoteAge = S.qStart == null ? null : now - S.qStart;
  if (S.sceneAt == null || S.reduced) {
    // The smoke never made the stage (or reduced motion — no punch theatre):
    // exit on the plain cover fade after the dwell owed, plus a beat when a
    // reduced still is up.
    S.phase = "done";
    const wait = Math.round(coverWait(brandAge, quoteAge)) + (S.sceneAt == null ? 0 : 300);
    S.exitAt = now + wait;
    return wait;
  }
  const wait = Math.max(finishWait(quoteAge, MIN_READ), S.sceneAt + SCENE_FADE - now, 0);
  S.punchAt = now + wait;
  S.phase = "armed";
  S.cover.classList.add("scene-out");
  const total = Math.round(wait + PUNCH + HOLD + BOW + REST);
  S.exitAt = now + total;
  return total;
}
```

Replace with:

```js
export function finishBootScene() {
  const S = scene || chrome;
  if (!S) return 0; // boot paths that never posed the cover just fade
  const now = performance.now();
  if (S.phase !== "climb") return Math.max(0, Math.round((S.exitAt || 0) - now));
  if (S === scene && !S.reduced && S.sceneAt == null) {
    // Cache-cold first boot resolving before the smoke's stage naturally
    // opened: force the full reveal instead of the plain exit below, by
    // synthesizing whichever timestamps never got the chance to fire.
    const forced = forceSceneTimestamps(S);
    S.brandAt = forced.brandAt;
    S.qStart = forced.qStart;
    S.sceneAt = forced.sceneAt;
  }
  const brandAge = S.brandAt == null ? null : now - S.brandAt;
  const quoteAge = S.qStart == null ? null : now - S.qStart;
  if (S.sceneAt == null || S.reduced) {
    // The smoke never made the stage (or reduced motion — no punch theatre):
    // exit on the plain cover fade after the dwell owed, plus a beat when a
    // reduced still is up.
    S.phase = "done";
    const wait = Math.round(coverWait(brandAge, quoteAge)) + (S.sceneAt == null ? 0 : 300);
    S.exitAt = now + wait;
    return wait;
  }
  const wait = Math.max(finishWait(quoteAge, MIN_READ), S.sceneAt + SCENE_FADE - now, 0);
  S.punchAt = now + wait;
  S.phase = "armed";
  S.cover.classList.add("scene-out");
  const total = Math.round(wait + PUNCH + HOLD + BOW + REST);
  S.exitAt = now + total;
  return total;
}
```

Note on the final `wait` calculation: when forced, `quoteAge` can be negative
(`S.qStart` was just synthesized to a future timestamp). `finishWait` doesn't
need special-casing for this — algebraically, `S.sceneAt` is always
`>= S.qStart + MIN_READ` by construction, so `S.sceneAt + SCENE_FADE - now`
always dominates `finishWait(quoteAge, MIN_READ)` in the `Math.max`, whether
`quoteAge` is negative or not. This was verified by hand during planning; no
new branch is needed.

- [ ] **Step 2: Syntax-check**

Run: `node --check web/static/bootscene.js`
Expected: no output (success).

- [ ] **Step 3: Run the full Node test suite**

Run: `node test/bootscene.test.mjs`
Expected: every `PASS` line, process exits 0 — confirms Task 1's tests (which
exercise `forceSceneTimestamps` directly) are unaffected, and nothing else in
the file broke. (`finishBootScene()` itself touches the DOM — `S.cover`,
`document` — so it isn't unit-tested here; see Task 4 for its verification.)

- [ ] **Step 4: Commit**

```bash
git add web/static/bootscene.js
git commit -m "$(cat <<'EOF'
web: force the full boot scene on a cache-cold first boot

finishBootScene() now synthesizes any not-yet-opened stage timestamps
(brand/quote/scene) at their natural t0-relative offsets before falling
into the armed-finale path, whenever the full scene ticker is live and
reduced motion isn't in play — so the smoke/lights/BTTF-punch reveal
always plays on a member's very first boot instead of being skipped when
the real load finishes before the scene's natural stage gates. Every
other boot (cache-warm, reduced motion) is unaffected.

Design: docs/superpowers/specs/2026-08-05-force-full-boot-scene-design.md

Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>
EOF
)"
```

---

### Task 3: Changelog entry

**Files:**
- Create: `changelog/2026-08-11-force-full-boot-scene.md`

**Interfaces:** None — plain content file, embedded in the binary and served
at `/api/changelog`.

- [ ] **Step 1: Write the entry**

Create `changelog/2026-08-11-force-full-boot-scene.md`:

```markdown
🤖 Your very first boot now always plays the full loading scene — brand,
quote, then the smoke and lights climbing to eleven — even on a fast
connection. Every boot after that behaves exactly as before.
```

- [ ] **Step 2: Commit**

```bash
git add changelog/2026-08-11-force-full-boot-scene.md
git commit -m "$(cat <<'EOF'
docs: changelog — force full boot scene on cache-cold first boot

Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>
EOF
)"
```

---

### Task 4: Manual verification on a live canary

**Files:** none (no code changes — operational verification only).

Per `CLAUDE.local.md`: manual verification rides a per-session live canary,
not a hand-run local server.

- [ ] **Step 1: Stand up the canary**

```bash
./deploy/ops canary create force-full-boot-scene
./deploy/ops canary deploy force-full-boot-scene
```

This builds the current branch and deploys it pinned to
`test-force-full-boot-scene.fi.dev.11ch.at` (dev mesh default).

- [ ] **Step 2: Verify the cache-cold path forces the full scene**

Open the canary URL in a **fresh private/incognito window** (guarantees no
local IndexedDB/localStorage snapshot — genuinely cache-cold), sign in or
follow an invite, and watch the boot: confirm the brand → quote → smoke/lights
→ BTTF punch sequence plays in full, even though the canary itself resolves
fast. This is the behavior that was previously skippable and is the core of
this change.

- [ ] **Step 3: Verify cache-warm boots are unaffected**

Reload the same tab (now cache-warm — a local store snapshot exists). Confirm
it behaves exactly as before: a fast plain fade with no forced smoke/punch
theatre (the staged cover may still show partial stages if the reload happens
to be slow, per existing behavior — just confirm nothing is forced this time).

- [ ] **Step 4: Verify reduced motion is still exempt**

In devtools, enable "Emulate CSS prefers-reduced-motion: reduce", clear site
storage for the canary origin, and reload. Confirm the boot takes the plain
adaptive fade exit — no forced smoke/punch — per the stated exemption.

- [ ] **Step 5: Tear down the canary**

```bash
./deploy/ops canary destroy force-full-boot-scene
```

---

### Task 5: Push and open a draft PR

**Files:** none.

- [ ] **Step 1: Push the branch**

```bash
git push -u origin worktree-force-full-boot-scene
```

- [ ] **Step 2: Open the PR**

```bash
gh pr create --draft --title "web: force the full boot scene on a cache-cold first boot" --body "$(cat <<'EOF'
## Summary
- `finishBootScene()` now synthesizes any not-yet-opened boot-scene stage
  timestamps at their natural offsets before falling into the armed-finale
  path, so the smoke/lights/BTTF-punch reveal always plays on a member's
  very first (cache-cold) boot — instead of being skipped when the real load
  finishes before the scene's natural stage gates. Every other boot
  (cache-warm, reduced motion) is unaffected.
- New pure helper `forceSceneTimestamps` (Node-tested) does the synthesis;
  no other function or `shell.js` changes.

Design: `docs/superpowers/specs/2026-08-05-force-full-boot-scene-design.md`

## Test plan
- [x] `node test/bootscene.test.mjs` — new + existing tests pass
- [x] `node --check web/static/bootscene.js`
- [x] Manual verification on a per-session canary: cache-cold forces the
      full scene, cache-warm and reduced-motion boots are unaffected

Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>
EOF
)"
```

---

## Self-Review

- **Spec coverage:** §1 (no new signal) → satisfied by construction (no
  `shell.js` changes anywhere in this plan). §2 (the mechanic) → Task 1 +
  Task 2. §3 (components & data flow) → Task 1 (helper) + Task 2 (call site),
  matches the spec's file list exactly. §4 (edge cases) → reduced-motion and
  chrome-only both handled by the `S === scene && !S.reduced` guard in Task 2;
  idempotence is untouched (the guard only fires once per phase, matching the
  existing top-of-function phase check); quote-library mid-fetch needs no
  handling (unrelated to timestamps). §5 (testing) → Task 1's tests match the
  spec's three stated properties (never schedules into the past, preserves
  natural spacing, ~6.36s ceiling) plus `node --check` (Task 2) and manual
  canary verification (Task 4). Out-of-scope items (native, cache-warm/
  reduced-motion behavior changes) are respected — no task touches them.
- **Placeholder scan:** no TBD/TODO/"add appropriate"/"similar to Task N"
  found — every step has literal code or exact commands.
- **Type consistency:** `forceSceneTimestamps(S)` returns `{ brandAt, qStart,
  sceneAt }` in Task 1; Task 2 destructures exactly those three property names
  off the same object (`forced.brandAt`, `forced.qStart`, `forced.sceneAt`) —
  consistent.
