# 🤖 Design guide: components, layout, and context

A reference for anyone (human or agent) building UI in this codebase — the
shell (`web/static/style.css`), a mini-app (`web/static/apps/*.js`, see
`web/static/apps/README.md`), or a native screen. Its job is narrow: catalog
what already exists so new UI reuses it, and state the three things every
surface must hold up under regardless of what it's for.

**The problem this solves.** Every mini-app ships its own CSS in its own file
(`web/static/apps/README.md`) — that's deliberate, apps stay self-contained.
But in practice most apps invent their own prefixed one-offs (`ln-btn`,
`gh-empty`, `dns-c`, `vault-btn`, …) for things the shell already has a name
for: a button, a list row, an empty state, a labelled field. That's not wrong
— an app-scoped class beats a generic name colliding across apps — but reach
for an existing pattern below **first**; only invent a new one when nothing
here fits.

**See it live.** `web/static/design-guide.html` (served at
`/static/design-guide.html` on any instance) renders every component below
with the real CSS, with a working theme + light/dark switcher — it's the
same picker the app itself uses, imported from `theme.js`, not a copy. This
file is the prose behind that page; read them together.

## Foundations: the tokens, not the values

Never hardcode a colour, radius, or shadow. Every theme (`classic`, `litroom`,
`lagoon`, `sunny`, `linen`, `plum`, plus light/dark for each) is a set of CSS
custom properties on `:root`/`[data-theme=…]` (`style.css` top of file) — use
the variable and every theme, and both colour schemes, follow for free:

| Token | What it's for |
|---|---|
| `--bg` / `--panel` / `--sidebar` | page background / raised surface (cards, sheets) / sidebar band |
| `--ink` / `--muted` | primary text / secondary text |
| `--border` | hairlines, dividers, input borders |
| `--accent` / `--accent-ink` | the theme's brand colour / text colour that sits on top of it |
| `--link` | inline links and link-styled buttons |
| `--bubble-me` / `--bubble-me-ink` / `--bubble-them` | the two message-bubble treatments — `--bubble-them` also doubles as the general hover/active wash (list rows, selected sidebar entry) |
| `--danger` / `--warn` | destructive / cautionary state (never colour alone — pair with text or an icon) |
| `--radius` | the app's corner-radius scale |
| `--shadow` | the app's elevation colour, for `box-shadow` |
| `--font-display` | the display/heading font (varies per theme) |

A component styled entirely from these tokens looks correct in every theme
without anyone testing every theme.

## Buttons

- **Primary** — a bare `<button>` is already the filled accent pill
  (`background: var(--accent)`, fully rounded, bold). Use it for the one loud
  action on a surface.
- **Secondary** — `<button class="secondary">`: quiet fill (`--bubble-them`),
  same shape. For the paired "or cancel" action.
- **Destructive** — `<button class="danger">`: transparent fill, `--danger`
  border and text. For remove/delete/ban-style actions.
- **Icon-only** — `.icon-btn`: transparent, square tap target, centers an SVG
  or glyph. Icon-only always needs an `aria-label` — there's no visible text
  to fall back on (accessibility statement: `docs/accessibility.md`).
- **Pill / chip button** — `.pill-btn` (+ `.pill-btn.quiet` for the muted
  variant): a smaller filled pill for inline actions (join/open rows, a
  discover-list CTA).
- **Link-styled** — `.linkish`: renders as a coloured text link but is a real
  `<button>` (keyboard + form semantics stay correct).
- **Disabled** — `button:disabled` is handled globally (dimmed, default
  cursor) — don't re-implement it per app.

## Form fields

- `input`, `textarea` inherit the app's shape and colours already — just use
  the bare elements.
- `.field-label` — a small muted label above a field.
- `.field-note` — a small muted helper line below a field.
- **Errors render inline, never as a floating toast** (this is a repo-wide
  rule — CLAUDE.md § Conventions). Use `.qf-error` / `.sheet-error`: they
  occupy layout space in the app's own colour (`--danger`) plus wording, so
  the failure is never colour-only.
- `.toggle-row` — a full labelled row that's clickable as a unit, for a
  checkbox setting (`<label class="toggle-row"><input type="checkbox">…`).
  `input.switch` swaps the checkbox for a sliding-switch look without
  changing its semantics.

## Lists and rows

- `.list-row` — a full-width, tappable row: leading content, trailing
  content, a bottom hairline. Add `.static` when a row in the list isn't
  interactive (kills the hover wash and pointer cursor).
- `.opt-row` (+ `.opt-desc`) — a choice with its consequence spelled out
  underneath: the label says *what*, `.opt-desc` says *so what*. Reach for
  this instead of a checkbox with a long run-on label.
- `.pick-section` — a small uppercase section heading inside a list (e.g.
  grouping bots under their own heading in a picker).

## Cards, sheets, and overlays

- `.card` — the raised-surface container (join/landing pages, standalone
  panels): panel background, border, radius, shadow, capped width. `.card.status`
  centers a spinner + message for a transient in-progress state.
- Modal flows use the existing `.overlay` (dim backdrop) around a
  `class="card sheet"` panel (`.sheet` layers max-width/max-height/scroll
  onto a `.card`), plus `.sheet-head` / `.sheet-foot` for the header row and
  trailing action row — don't build a new modal shell per feature.

## Chips

- `.chip-row` + `.action-chip` — the one-tap action chips a bot or app
  attaches under a message (`docs`/CLAUDE.md § "action invokes a response").
  `.action-chip--spent` for a chip whose action has already been taken
  (answered/skipped — reads as a quiet record, not a still-live control);
  `.action-chip--trailing` to push a chip (or chip group) to the row's far
  end.

## Filters and segmented controls

- `.filter-btn` / `.filter-row` — an icon button that opens a menu of
  narrowing filters, with menu rows in `.filter-row` (mirrors the general
  `.menu-item` look).
- `.appearance-seg` — a segmented control (equal-width buttons, one
  `aria-pressed="true"`) for a small closed set of mutually-exclusive
  choices (used today for light/dark/system).

## Layout: `.app-container` and `.app-empty`

- `.app-container` — a full-pane app's content wrapper: caps line length on
  wide desktop (`max-width: 640px`), collapses to full width plus a
  comfortable gutter on a phone. `bookmarks.js` and `schema-render.js` (the
  shared engine behind `todo.js` and `remind.js`) use this now; `connect.js`,
  `vault.js`, `appstudio.js`, and `admin.js` still hand-roll their own
  near-identical version — migrate them here as they're touched, rather than
  adding yet another copy.
- `.app-empty` — a full-pane app's "nothing here yet" placeholder: centered,
  muted, breathing room above and below. `bookmarks.js` and
  `schema-render.js` had defined this identically, independently, before it
  existed as a shared class — strong evidence it's the right default shape.
  `dnsimple.js`/`github.js`/`hubspot.js`/`linear.js`/`stripe.js`/`memory.js`/
  `vault.js` each have a smaller, left-aligned variant for an inline "no
  items" line inside a connector widget — a legitimately different shape
  (not a full-pane placeholder), not yet consolidated; a candidate for a
  future pass, not a `.app-empty` misuse.

**Bookmarks and To-do/Reminders are the exemplars.** Read `bookmarks.js` and
`schema-render.js`'s `schemaStyles` for what an app built entirely from this
catalogue looks like — bare `input`/`button` elements, `.app-container`,
`.app-empty`, no reinvented one-offs for anything this guide already names.

## Utilities

- `.hidden` — `display: none !important`. The standard way to hide/show a
  node from JS; don't hand-roll `style.display` toggling.

---

## Every surface must work at every viewport width

lchat runs from a ~360px phone to a wide desktop window, and — for a
companion app — inside a **narrower split pane**, not just a full browser
tab (`web/static/apps/README.md § Views`). There's no separate "mobile app" to
carry the burden; the same DOM and CSS render everywhere.

- **Default to fluid layout, not breakpoints.** `flex-wrap: wrap`,
  `min-width: 0` on flex children (so text can actually ellipsis/shrink
  instead of blowing out the row), `grid` with `auto-fit`/`minmax()`, and
  `clamp()` for type/spacing get you most of the way with zero media
  queries. Most existing app CSS in `web/static/apps/*.js` has no `@media`
  rule at all — it just doesn't need one.
- **Reach for `@media` only for real structural change** (stacking columns,
  hiding a secondary pane) — and when you do, match the shell's own
  breakpoint, `(max-width: 720px)` (`style.css` — it's what splits the
  sidebar/thread-pane and disables the Chat/Split/Interface toggle's Split
  option on mobile), so your app's "narrow" agrees with the shell's.
- **Test narrow before calling a surface done** — resize down to ~360–390px
  (a small phone) as well as a companion split pane (roughly 320–420px wide
  on desktop), not just a full desktop window.
- **Long content wraps or truncates, it never causes horizontal scroll.**
  Use `overflow-wrap: anywhere` on unbroken user-entered text (a URL, a long
  name — the pattern `.ln-name`/`.gh-name` in `apps/linear.js`/`apps/github.js`
  use), or `text-overflow: ellipsis` with `white-space: nowrap` when a single
  line must stay one line (`.thread-title`/`.side-head .title` in
  `style.css`).

## Design for the context you might be rendered in — you often won't know it

An app's `render` can't assume where it's mounted. The same app file may run:

- **as a personal, single-member thread** (`personal: true`) — full-pane,
  takeover;
- **as a companion pane alongside chat** (an app with `chatMessage`) — a
  *narrower* half-width or Interface-only view, not the full window;
- **shared in a group chat, with many members' data folded in**
  (`groupCapable`/`shared`) — the state you're rendering may hold entries
  from members you've never seen, in numbers you don't control.

(The flags and what each combination means: `web/static/apps/README.md §
Instance & discovery flags`.)

Concretely:

- **Don't hardcode "there's one person's worth of data here."** A list that
  looks fine with 3 todo items needs to hold up with 300, and with entries
  from a dozen different members (attribute them — a name/avatar per row,
  not just the content).
- **Don't assume you own the whole viewport.** A layout built at "full
  browser tab" width will visually break the moment the same app renders in
  a Split pane — test that shape too, not just full-pane.
- **Empty states are not optional.** A shared app instance starts with zero
  data for everyone; render something intentional (see the "Rendering a
  surface" note in `web/static/apps/README.md` — return nothing / a quiet
  placeholder, never a blank void that reads as broken).
- **Never assume desktop chrome (hover, right-click, a mouse).** Every
  interaction needs a touch-equivalent — see CLAUDE.md § Conventions'
  `isCoarse` platform-split rule for the existing long-press/hover-strip
  pattern to follow.
