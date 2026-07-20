# 🤖 The Family Pack — a shared design system for member apps

A set of ready-to-paste **member apps** for using Eleven with a family: things to
share with a spouse, things for the whole family, and things just for the kids.
Every file in this folder is a complete, sandbox-legal member app — paste it into
**＋ New chat → Apps → App Studio → Deploy**, or ask your instance's Eleven bot to
build it.

This document is the **design system** they all share. Member apps run in an
opaque-origin sandbox and may import **only** from `../apps.js` and
`../format.js` (`docs/building-member-apps.md`), so there is *no way to import a
shared stylesheet or component library*. The system is therefore a **convention**:
one **byte-identical core CSS block** — namespaced to each app — copied verbatim
into every file's `styles`, plus the component recipes and rules below. Read this
once; then every app in the folder reads as one product.

> **How the shared block stays shared.** Each app's `styles` opens with the core
> block, every class prefixed with that app's `name` (so `habit` →
> `.habit-app`, `.habit-hero`, …). Below a `/* ── app-specific ── */` divider it
> adds only what's unique to that app. To audit drift, diff the core region of any
> two apps: it should differ only by the prefix.

## Design language

Warm, soft, unmistakably *domestic* — this is the family fridge, not a dashboard.

- **One accent, the member's own.** Never hard-code colour. Everything paints
  from the theme variables (`--bg`, `--panel`, `--ink`, `--muted`, `--border`,
  `--accent`, `--accent-ink`, `--link`, `--bubble-me`, `--bubble-me-ink`,
  `--bubble-them`, `--danger`, `--warn`, `--radius`, `--shadow`,
  `--font-display`), so each app follows light/dark and the member's chosen
  theme automatically. The only literal colours allowed are inside an emoji.
- **8-point rhythm.** Spacing is a multiple of 4/8. Padding, gaps, and radii come
  from the scale below — nothing bespoke.
- **Big, soft, tappable.** Rounded cards (16px), pill controls, and a **≥44px**
  hit target on everything interactive — a five-year-old uses these too.
- **A hero, always.** Every app opens with the same header band: the app's glyph,
  its title, and a **live stat subline** ("3 left · 2 done today") that makes the
  surface feel alive before you touch it.
- **Empty states have a face.** No blank pane ever: a big glyph, a warm line, a
  hint at the first action.
- **Delight is quiet.** Micro-interactions (a check settling, a star popping) are
  ≤200ms and **all gated behind `prefers-reduced-motion`**. Nothing pulses
  forever; nothing blocks input.

## The tokens (spacing / radius / type)

| token | value | use |
|---|---|---|
| space-1 | 4px | tight gaps |
| space-2 | 8px | default gap between controls |
| space-3 | 12px | card padding sides, bar padding |
| space-4 | 14–16px | card padding, hero padding |
| space-6 | 24px | section separation, scroll bottom pad |
| radius-card | 16px | cards |
| radius-control | 12px | inputs, buttons |
| radius-pill | 999px | chips, stars, avatars |
| type-title | 17px / 650 | hero title |
| type-body | 15px / 400 | rows, inputs |
| type-meta | 12.5px / 600 | sublines, chips, stats |

All numbers render `font-variant-numeric: tabular-nums`, format with
`toLocaleString()`, and **pluralise** ("1 star" / "2 stars") — a project rule
(`CLAUDE.md`). A tiny `plural(n, one, many)` helper lives in each app that shows
counts.

## Accessibility (shipping requirement — WCAG 2.2 AA)

- Icon-only buttons get an `aria-label`; toggle buttons get `aria-pressed`.
- Focus is visible: every control carries the `:focus-visible` ring from the core
  block. Nothing is reachable only by pointer.
- State is never colour alone — pair colour with a glyph, a label, or a shape.
- Contrast holds in light and dark because we only use theme variables.
- Motion respects `prefers-reduced-motion` (the core block's final rule disables
  all animation/transition under it).
- Hit targets are ≥44px; drags always have a tap alternative.

## The core CSS block (copy verbatim; swap `PFX` → the app's `name`)

```css
/* ── family design system · core (keep in sync across the pack) ── */
.PFX-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.PFX-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.PFX-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.PFX-hero-txt { flex:1; min-width:0; }
.PFX-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.PFX-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.PFX-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.PFX-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel);
  position:sticky; bottom:0; z-index:2; }
.PFX-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg);
  color:var(--ink); }
.PFX-field::placeholder { color:var(--muted); }
.PFX-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center;
  justify-content:center; gap:6px; transition:transform .12s ease, filter .12s ease; }
.PFX-btn:hover { filter:brightness(1.05); }
.PFX-btn:active { transform:scale(.97); }
.PFX-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.PFX-btn.icon { min-width:44px; padding:0; font-size:18px; }
.PFX-btn:disabled { opacity:.45; cursor:default; }
.PFX-card { background:var(--panel); border:1px solid var(--border);
  border-radius:16px; padding:14px; box-shadow:var(--shadow); }
.PFX-row { display:flex; align-items:center; gap:12px; }
.PFX-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px;
  border-radius:999px; background:var(--bubble-them); color:var(--muted);
  font-size:12px; font-weight:650; font-variant-numeric:tabular-nums; }
.PFX-empty { margin:auto; text-align:center; color:var(--muted);
  display:flex; flex-direction:column; align-items:center; gap:8px; padding:48px 24px; }
.PFX-empty-glyph { font-size:44px; line-height:1; }
.PFX-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.PFX-empty-hint { font-size:13px; max-width:26ch; }
.PFX-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px;
  border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .PFX-app *, .PFX-app *::before, .PFX-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; }
}
```

## Component recipes (built from the core)

- **Hero** — `<header class="PFX-hero"><span class="PFX-hero-glyph">🛒</span>
  <div class="PFX-hero-txt"><h1 class="PFX-hero-title">Groceries</h1>
  <div class="PFX-hero-sub">3 to buy · 12 done</div></div>…</header>`. The subline
  is derived from state every render.
- **Scroll body** — the one flex-growing region; everything between hero and bar
  scrolls. Cards/rows are its children.
- **Composer bar** — sticky bottom `PFX-bar` with a `PFX-field` + `PFX-btn`.
  **Never use a `<form>` / native submit.** The sandbox has no `allow-forms`, so a
  real submission logs `Blocked form submission…` in the console *even when
  `preventDefault` is called* (verified — per-form and global-capture both fail
  to suppress it). Build the bar as a plain `<div>`, make the button
  `type="button"` with `onclick`, and wire Enter with a keydown listener:

  ```js
  const bar = document.createElement("div"); bar.className = "PFX-bar";
  const input = document.createElement("input"); input.className = "PFX-field";
  const btn = document.createElement("button"); btn.type = "button"; btn.className = "PFX-btn";
  const submit = () => { const t = input.value.trim(); if (!t) return; ctx.emit(/*…*/); input.value = ""; input.focus(); };
  btn.onclick = submit;
  input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
  bar.append(input, btn);
  ```

  Set `type="button"` on **every** button you build — a typeless `<button>` that
  ever ends up inside a form defaults to `submit`. (Note: the platform authoring
  guide still recommends `<form>`+`onsubmit`; that's wrong for this sandbox —
  `smoke.mjs` fails the build if any app leaves a `<form>` element in its tree.)
- **Card / row** — `PFX-card` for standalone objects, `PFX-row` for list lines.
- **Chip** — counts, tags, dates.
- **Empty state** — glyph + title + hint, centred, shown when the collection is
  empty.
- **Stat tiles** (dashboards) — a row of `PFX-card`s each with a big
  `tabular-nums` number over a `PFX-hero-sub`-styled label.

## Viewer-aware rendering — the three levels of "who sees what"

Thread-level encryption gives an app *shared* state: every member of a thread
decrypts every event and snapshot, by construction. That's the floor, not a
ceiling. Three levels of visibility sit on top of it:

- **Level 0 — shared state, shared render.** Everyone sees everything (grocery,
  mealvote). The default.
- **Level 1 — shared state, *viewer-aware render*.** Everyone's device holds the
  full state, but `render` curates what it *draws* per person using `ctx.me`.
  This is a **courtesy, not a vault**: it stops the accidental spoiler and
  personalises the view, but anyone who inspects the fold sees everything. Right
  for a *cooperative* family; wrong when the viewer is the adversary.
- **Level 2 — cryptographic per-member sealing** (seal-to-a-subset, bot-mediated
  DMs, exclusion threads). Actually unreadable. Not expressible in a sandboxed
  member app today (the sandbox is keyless) — it needs the host or a bot.

**The pack uses Level 1 where visibility should differ.** The convention:

1. Events carry an **audience key** — a `forUid` (this is *for* that member) or a
   `byUid` (this was *from* that member). Never invent roles the roster can't
   confirm; derive "who exists" from participation (`e.uid`/`e.name` on events).
2. `render` compares that key to `ctx.me` and decides what to draw. The canonical
   move is *omission*: `if (r.forUid === ctx.me) continue;` — don't paint what's
   meant to be hidden from the current viewer.
3. **Say it's a courtesy in the UI** when you hide something (see giftlist's 🙈
   note). Honesty about the trust boundary is part of the design.
4. **Never project viewer-private data into a companion Chat line.** A
   `chatMessage` is one shared string, not viewer-aware — so it would leak. Return
   `null` for any event a viewer shouldn't universally see (giftlist narrates
   *wishes* but never *reservations*).

Reference implementations in the pack: **giftlist** (reservations hidden from
their recipient — the full example), **askparent** (the asker doesn't get the
Approve/Decline buttons on their own request), **chorechart** (your own
leaderboard row marked "(You)", hero speaks to your week).

## Known rough edges — where a name promises more than the sandbox enforces

A member app runs on a shared, symmetric thread key and gets **no roles and no
per-member authorisation**: every member can emit every event (nothing at the
platform stops a kid from sending a "a parent decided" event), the sandbox
exposes no "who is a parent" fact, and there's **no way to actively ping** a
specific member. So any app whose *concept* leans on an authority ("a parent
approves", "a parent grants the allowance") is, mechanically, **"anyone can, by
convention"** — fine for a cooperative family, but the name claims more than the
code enforces. Noted here, **not yet built**. The real fix is the same each time:
designate the grown-ups in the fold as a **Level-1 role** and gate the privileged
action + companion-hide the controls on it (still a courtesy, not cryptographic),
and put a `notice` on the trigger event for an actual alert — or rename to drop
the authority implication.

- **askparent** — framed as "ask a parent", but *anyone except the asker* can
  Approve/Decline (there's no parent role — only a self-approval guard), and it
  never actually *asks*: a request sits in a passive queue with no ping (just the
  companion chat line, when it's added to the family group).
- **allowance / screentime** — read as parent-controlled banks, but any member
  can credit or debit any "kid" (a kid is a free-text name, not a member, and no
  event is authorised) — a child could top up their own balance or minutes.
- **stickers** — a reward board anyone can award themselves stars on; nothing
  gates "earn a star" to a grown-up.
- **chorechart** — milder: claiming a chore *done* is self-reported and
  unverified; the leaderboard runs on the honour system.

The honest counter-example is **giftlist**: it doesn't pretend to enforce
anything — it labels its hidden reservations a *courtesy, not a vault* right in
the UI. That candour is the interim fix for the apps above too: say plainly
what's on the honour system, or build the Level-1 role gate.

## Fit for purpose? Evidence from building this pack

Building 21 *real* family apps — not toys chosen to flatter the framework —
produced a consistent verdict: the member-app platform is genuinely good for
**personal, cooperative, single-thread** tools (lists, trackers, journals,
games), and genuinely **unfit** for anything a household or organisation actually
needs the moment it touches **authority, privacy, targeting, or enforcement**.
The sharpest part is that the *server already has the primitives* — the app
runtime just walls them off, and two core design choices (the keyless sandbox and
the convergent fold) actively prevent them. Each finding below is grounded in an
app we shipped:

1. **Authority exists server-side but never reaches apps.** Eleven has *access
   levels* (tiers, `docs/community-and-tiers.md`): admin-assignable roster roles
   — not just paid — each carrying **its own key**. That is *exactly* a
   "parents vs children" primitive, with cryptographic backing. Yet none of it
   is exposed to an app: `ctx` carries no tiers, and the sandbox withholds the
   roster entirely. So `askparent`'s "a parent decides" degrades to "anyone but
   the asker", and `allowance`/`screentime`/`stickers` can be self-served by the
   very child they're meant to govern.
2. **No per-member privacy inside a thread.** A thread has one symmetric key;
   every member decrypts every event and snapshot. The best a sandboxed app can
   do is *render-hide* (`giftlist`), which the app itself labels a **courtesy,
   not a vault**. A surprise a determined kid can't peek at is impossible without
   cryptographic sealing the sandbox can't perform.
3. **The fold can't authorise — so nothing is enforceable.** Reducers are pure
   and see only `e.uid` + `{id, ts}`; they hold no role/tier data, and folds
   replay, so "only a parent may approve" can't live in state — only be hidden
   in render. Every member can emit every event on the shared log; a hidden
   button is a suggestion, not a rule.
4. **No roster, no targeting, no real notification.** Sandboxed apps can't
   enumerate members — they rebuild a *pseudo-roster from participation*
   (whoever has emitted an event), so a member who hasn't acted is invisible.
   And a `notice` reaches everyone who receives the event, never a chosen person
   or role — so "ask a parent" can't actually *ask*; it's a passive queue, not a
   ping.
5. **The convergent fold fights the whole class of features.** "Two devices that
   fold the same events reach the same state" is load-bearing (snapshots, native
   parity, the event vectors) — and it is precisely what makes per-viewer or
   per-role state impossible except as a render illusion.
6. **The sandbox's own contract was wrong in the docs.** Native `<form>`
   submission silently logged a scary console error, the platform's global
   handler didn't suppress it, *and the authoring guide taught the broken
   pattern* — the runtime and guide both needed fixing (PR #1180). A platform
   whose own guide misdescribes its sandbox has not been exercised by real
   third-party authoring.
7. **The default dev path doesn't even run them sandboxed.** `LCHAT_APPS_DIR` /
   `--apps-dir` loads these as **trusted, full-page custom apps**, not through
   the sandbox they're authored against — so the constraints above aren't
   exercised by the very tool you'd iterate with.

**None of this is a bug** — it's the platform being scoped to a narrower purpose
than the word "apps" implies. The building blocks to widen it exist: expose tier
membership to `ctx` for admin-defined **role gating** (Level 1); add
host-mediated **seal-to-tier / seal-except** primitives for real enforcement and
privacy (Level 2 — the keyless sandbox can't do it alone); and give `notice` a
target so an app can reach a person or a role. Until then, the honest posture is
`giftlist`'s: **say what's on the honour system, and don't ship a name the
platform can't back.**

## Placement grammar (who each app is for)

- **Just you** — `places: ["you"]` (a gift list you keep private).
- **You + a chat** — `places: ["you", "chat"]` — the default for this pack: keep a
  personal copy *and* let it be added to a shared thread (your couple chat, the
  family group), where everyone folds the same state. **Remember there is no
  per-member secrecy inside a shared thread** — every member decrypts all of an
  app's state, so "hidden from my spouse" apps must be `["you"]` only.
- **Whole space** — add `"space"` for a command usable from every chat with one
  shared instance.

## The manifest (fields every app in the pack sets)

`name` (== the CSS/event prefix), `title`, `glyph`, `initialState`, `events`,
`render`, `styles`, `places`. List-like apps add `commands` + `defaultCommand` +
`chatMessage` so they double as companions with quick-capture. Games and boards
stay takeover (no `chatMessage`).

## The apps

**For your spouse (a private two-person chat):**
`grocery` · `chores` · `budget` · `datejar` · `mealplan` · `giftlist` (personal).

**For the whole family:**
`chorechart` · `whoswhere` · `allowance` · `screentime` · `mealvote` ·
`gratitude` · `packing`.

**Just for the kids:**
`stickers` · `readinglog` · `habits` · `countdown` · `askparent` · `kudos` ·
`tictactoe` · `memory`.

Every file passes `node tools/check-app.mjs web/static/apps-disabled/family/<app>.js`.
</content>
</invoke>
