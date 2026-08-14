// Mini-apps: small client-side programs that trade typed events over the same
// end-to-end-encrypted thread stream chat uses. The server only ever sees
// ciphertext, so it can't route or run app logic — an app lives entirely in the
// browser and derives its state by folding the thread's event stream. In other
// words: the encrypted thread log IS the app's database.
//
// An app is four small things:
//   - an events map — `{ "todo.add": (state, event) => state }`. Its KEYS are the
//     event types the app owns (`todo.add`), carried as `type` inside the payload
//     exactly like a chat message's type (old clients that don't know the app just
//     ignore them); its VALUES fold each event into new state. One declaration is
//     the whole model — the owned types and the reducer are both derived from it,
//     so there's no separate `types` array to keep in sync.
//   - an initialState factory — `() => ({ items: [] })`, the empty state.
//   - commands it registers (`/todo …`) that emit events.
//   - a surface where its state renders (full-pane for a personal app, a panel
//     above the feed for a shared one; plus an optional inline stream line).
//
// State is folded from the messages currently loaded for a thread (the "window"
// the client already holds). That's enough to prove the model; a later snapshot
// blob can make state survive reload/late-join without re-folding history — the
// reducer shape here is deliberately snapshot-ready.

import { BOT_COMMANDS } from "./bot-commands.js";
import { parseMessage, renderTree } from "./markdown.js";

const apps = [];
const typeOwner = new Map(); // event type → owning app
const commandOwner = new Map(); // "/todo" → owning app (app commands; bot commands live in BOT_COMMANDS)

// injectStyles adds a <style> once, keyed so re-registration never duplicates
// it. This is how an app ships its own CSS *inside its own file* — no edits to
// the shared stylesheet, so a mini-app is a single self-contained module. Runs
// only in the browser (guarded so apps.js stays importable in Node tests).
function injectStyles(key, css) {
  if (!css || typeof document === "undefined") return;
  const id = "app-style-" + key;
  if (document.getElementById(id)) return;
  const el = document.createElement("style");
  el.id = id;
  el.textContent = css;
  document.head.appendChild(el);
}

// The framework's own chrome: the panel mount + per-app section, and the generic
// stream line. Everything app-specific ships in the app's own `styles`. Injected
// on load so nothing mini-app-related has to live in the shared style.css.
injectStyles(
  "framework",
  `.app-surface { display: flex; flex-direction: column; flex: 0 0 auto; }
.app-panel {
  padding: 10px 16px; border-bottom: 1px solid var(--border);
  background: var(--panel); max-height: 40vh; overflow-y: auto;
}
.app-panel:empty { display: none; }
.app-line { align-self: center; font-size: 12px; color: var(--muted); padding: 4px 0; text-align: center; }
/* Personal app-thread: the app renders full-pane instead of the chat feed.
   The hides target the CLASSIC elements only (direct children of the thread
   view), so an app is free to reuse the same class names — e.g. the chat app
   builds a .feed/.composer of its own inside the pane and inherits the original feed's
   stylesheet wholesale. */
.app-pane { display: none; }
.thread-view.app-mode > .feed,
.thread-view.app-mode > .app-surface,
.thread-view.app-mode > .composer,
.thread-view.app-mode > .composer-float,
.thread-view.app-mode > .typing,
.thread-view.app-mode > .typeahead,
.thread-view.app-mode > .composer-reply,
.thread-view.app-mode > .composer-edit,
.thread-view.app-mode > .drop-overlay { display: none !important; }
.thread-view.app-mode .app-pane {
  display: flex; flex-direction: column; flex: 1 1 auto; min-height: 0;
  overflow-y: auto; padding: 16px; gap: 10px;
}
/* A command's transient results panel (see openCommandPanel): in-flow chrome
   above the composer (default) or above the feed (.cmd-panel--top), occupying
   layout space — never floating over content (CLAUDE.md). */
.cmd-panel {
  flex: 0 0 auto; display: flex; flex-direction: column; min-height: 0;
  background: var(--panel); border-top: 1px solid var(--border);
  box-shadow: 0 -6px 18px var(--shadow); /* a subtle lift off the feed above */
}
.cmd-panel--top {
  border-top: none; border-bottom: 1px solid var(--border);
  box-shadow: 0 6px 18px var(--shadow); /* pinned at the top — cast downward */
}
.cmd-panel-head {
  display: flex; align-items: center; gap: 6px; padding: 8px 14px 0;
  font-size: 12px; color: var(--muted);
}
.cmd-panel-title { font-weight: 600; flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.cmd-panel-extra { flex: 0 0 auto; display: flex; align-items: center; }
.cmd-panel-x {
  flex: 0 0 auto; display: inline-flex; align-items: center; justify-content: center;
  border: none; background: none; color: var(--muted);
  font-size: 16px; line-height: 1; padding: 4px; cursor: pointer; border-radius: 6px;
}
.cmd-panel-x svg { width: 16px; height: 16px; display: block; }
.cmd-panel-x:hover { color: var(--ink); background: var(--bubble-them); }
.cmd-panel-body { padding: 8px 14px 10px; max-height: 34vh; overflow-y: auto; }
/* The side placement: a full-height right column — a vertical sidebar for
   list-shaped panels (views). The root reserves the gutter with padding, so
   the column occupies real layout space (nothing floats over content); on
   narrow screens it falls back to the in-flow bottom band. */
@media (min-width: 721px) {
  .chatapp-root.has-side-panel { padding-right: min(340px, 40%); }
  .cmd-panel--side {
    position: absolute; top: 0; right: 0; bottom: 0; width: min(340px, 40%);
    border-top: none; border-left: 1px solid var(--border);
    box-shadow: none;
  }
  .cmd-panel--side .cmd-panel-head { padding-top: 12px; }
  .cmd-panel--side .cmd-panel-body { max-height: none; flex: 1 1 auto; }
}
/* An app's glyph avatar (sidebar + header) and the "app" badge on its row. */
.app-avatar { display: flex; align-items: center; justify-content: center; background: var(--bubble-them); font-size: 18px; }
/* A vendored brand logo inside an avatar or notice glyph slot (appGlyphInto):
   sized to sit like the emoji it replaces, inked like text. */
.app-logo svg { width: 55%; height: 55%; display: block; color: var(--ink); }
.local-notice-glyph.app-logo svg { width: 14px; height: 14px; }
.app-badge {
  font-size: 10px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em;
  color: var(--muted); background: var(--bubble-them); border-radius: 6px;
  padding: 1px 5px; margin-left: 6px; vertical-align: middle;
}
/* The space band's row badge: the same pill, tinted to the accent so a space
   home reads differently from a personal app-thread at a glance — but the
   word "space" carries the meaning (state is never color alone). */
.app-badge.space-badge { color: var(--accent-ink, #fff); background: var(--accent); }
/* A space copy's tile pairs the SPACE's photo with the app's glyph as EQUAL
   halves — two same-sized circles, photo upper-left, glyph lower-right,
   overlapping on the diagonal — so the space row and the personal app-thread
   stop being visual twins, and neither identity reads as subordinate.
   Reinforcement only: the row's title, badge, and resting line carry the
   state in words. */
.space-app-avatar { position: relative; background: none; }
.space-app-photo {
  position: absolute; top: 0; left: 0; width: 65%; height: 65%;
  border-radius: 50%; background-size: cover; background-position: center;
}
.space-app-glyph {
  position: absolute; right: 0; bottom: 0; width: 65%; height: 65%;
  display: flex; align-items: center; justify-content: center; font-size: 12px;
  background: var(--bubble-them); border: 1px solid var(--border); border-radius: 50%;
}
/* Place badges — where an app copy lives ("This chat" / "Everyone" / "Yours";
   the places grammar, docs/space-apps.md). Same pill as .app-badge: the words
   carry the meaning, colour identity can come with a later design pass. */
.place-badge {
  font-size: 10px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em;
  color: var(--muted); background: var(--bubble-them); border: 1px solid var(--border);
  border-radius: 6px; padding: 1px 5px; margin-left: 6px; vertical-align: middle; white-space: nowrap;
}
/* The one-time orientation card atop a shared app's Interface pane: says WHERE
   this copy lives. In-flow (occupies layout space, never floats — CLAUDE.md),
   dismissed once per copy. .group-app-root is the app's own container under
   it, so an app's render can never wipe the host's card. */
.place-card {
  flex: 0 0 auto; display: flex; align-items: baseline; gap: 6px;
  font-size: 12.5px; color: var(--muted); background: var(--bubble-them);
  border: 1px solid var(--border); border-radius: 8px; padding: 8px 10px; margin-bottom: 10px;
}
.place-card b { color: var(--ink); font-weight: 600; white-space: nowrap; }
.place-card span { flex: 1 1 auto; }
.place-card button {
  border: none; background: none; color: var(--muted); font-size: 14px; line-height: 1;
  cursor: pointer; padding: 0 2px; border-radius: 4px; flex: 0 0 auto; align-self: center;
}
.place-card button:hover { color: var(--ink); }
.group-app-root { flex: 1 1 auto; min-height: 0; display: flex; flex-direction: column; }`,
);

// namespace(ns) is the one-declaration helper an app uses to derive every string
// it prefixes with its own name — so the prefix lives in ONE place and can never
// drift (Invariant #4: event types are globally unique, namespaced by app). It
// returns a tiny resolver:
//   N.ev("add")  → "todo.add"   — an event TYPE (joined with ".", the wire string
//                                  that crosses to native — see the event-vector
//                                  contract; the helper only spells it, it does
//                                  not change it)
//   N.cls("item")→ "todo-item"  — a CSS CLASS name (joined with "-")
// Use it for the `events` map keys (computed: `[N.ev("add")]: …`), for `ctx.emit`
// types, for `e.type === N.ev("add")` comparisons, and for className / selector
// strings in render. `ev` passes a name that already carries a "." through
// untouched, so a full type ("chat.msg") or another app's type still resolves —
// which keeps migration a safe find-and-replace. Pure + exported so it's unit
// tested without a DOM, and mirrored in the sandbox SDK (sandbox-frame.js) so a
// member app gets the identical helper.
export function namespace(ns) {
  const base = String(ns || "");
  return {
    ns: base,
    ev: (name) => (name != null && String(name).includes(".") ? String(name) : base + "." + name),
    cls: (name) => base + "-" + name,
  };
}

// defineApp registers a mini-app. Called at module load by each app file. Fields:
//   name, title, glyph — identity (title/glyph shown in the sidebar + header)
//   places — WHERE the app can live, the one placement declaration
//          (docs/space-apps.md): any subset of ["you", "chat", "space"].
//          "you" — a PERSONAL instance: its own single-member app-thread,
//          opened from the Apps menu and rendered full-pane (drives the
//          sidebar/Apps-menu machinery, personal-command routing, and
//          defaultCommand). "chat" — addable to a group chat, one shared
//          instance for everyone there (see "group-scoped apps" below).
//          "space" — installable FOR THE WHOLE SPACE: one shared instance in
//          the hidden all-members space thread, its commands available in
//          every chat (see "space-wide apps" below). [] = host-mounted/
//          utility, never instantiable. Every shared place asks the same of
//          the app: a pure, idempotent, validating reducer, render off
//          ctx.threadId, per-user logic keyed on e.uid. (The legacy
//          generations — personal/groupCapable/spaceCapable, and scope before
//          them, #405 — are still accepted as INPUT because stored member-app
//          manifests carry them, but normalizePlaces folds them into `places`
//          and deletes them: nothing downstream reads a capability flag.)
//   namespace — the prefix for event types + CSS classes (defaults to `name`);
//          reach it as app.ns / ctx.ev / ctx.cls (see namespace() above)
//   listed: false — NOT user-instantiable; host-mounted only (the chat feed, the
//          setup/welcome conversations, the groupapps registry). Defaults to
//          `places.length > 0`. `listed:false` + places ["space"] is the
//          IMPLICITLY SPACE-PLACED shape (see instanceThread): a command-only
//          utility whose one shared copy is the space's, with no install
//          gesture because it has no Add button — /gif, whose Giphy key is
//          one value the whole space shares.
//   quiet: true — a command answering in place (ctx.reply/ctx.panel, or an event
//          it emits) must never itself force the app's PERSONAL thread into view.
//          The thread still exists and still receives every event — it's the
//          only place the interaction is durably recorded — this only affects
//          whether it's SHOWN: brand new → created but left hidden; already
//          visible → unaffected; was visible then closed → activity doesn't
//          reopen it (the user's own tap, e.g. an action-chip ctx.open(), still
//          does). See shell.js's createAppThread + the "msg" WS handler, and
//          issue #227. Irrelevant to a chat-placed app's shared instance — that
//          thread is the chat the user is already looking at, never created by
//          the command.
//   events        — the fold, as { "<type>": (state, event) => state }
//   initialState  — () => the empty state (seeded on the first event)
//   commands     — slash commands the app owns, as
//          { "/todo": (args, ctx) => {…} } or, to feed the "/" typeahead,
//          { "/todo": { run, desc: "Add a to-do", args: "<task>" } }.
//          `local: true` scopes a command to the app's OWN thread: it resolves
//          (and shows in the typeahead) only there, never globally — the
//          in-thread verb (/add) next to the global routing verb (/todo).
//   defaultCommand — the name of one of the app's commands that plain,
//          non-slash text typed into the app's thread runs — usually a local
//          verb (todo's "/add", so typing "buy milk" just adds it), but an app
//          whose global verb IS its in-thread grammar names that instead
//          (remind's "/remind"). Only honoured while NO bot member is in the
//          thread — with an LLM present, plain text stays a real message for
//          it to answer (see defaultCommandFor).
//   render, styles (styles injected once → self-contained)
//   snapshot: false — opt out of state snapshots (for an app whose state IS the
//          log, like chat, where snapshotting would duplicate the whole thread)
//   incremental: true — the framework does NOT clear the surface before render;
//          the app reconciles its own DOM (see keyedList) so appends are cheap
//          and scroll position survives re-renders
//   ephemeral(event, ctx) — handler for relay-only events (ctx.emitEphemeral):
//          never stored, never folded — presence traffic like typing
// The owned event types (app.types) and the reducer (app.reduce) are derived from
// `events` — one source of truth, so a type can never drift out of sync.
// appGlyphInto paints an app's identity mark into an avatar-ish element: its
// vendored brand logo (static in-code SVG — web/static/logos.js) when it has
// one, else its emoji glyph. The glyph stays the app's cross-surface fallback
// (native palettes and plain-string contexts can't render an SVG).
export function appGlyphInto(el, app) {
  // These avatar elements are reused across thread switches, and paintAvatar
  // may have left a photo behind as an inline background-image (e.g. Eleven's
  // app icon). innerHTML/textContent below replace the children but NOT that
  // style, so clear it first or the old photo shows through behind the mark.
  el.style.backgroundImage = "";
  if (app && app.logo) {
    el.classList.add("app-logo");
    el.innerHTML = app.logo; // static in-code SVG, never user content
  } else {
    el.textContent = (app && app.glyph) || "▦";
  }
}

export function defineApp(spec) {
  const app = { commands: {}, ...spec };
  // The places declaration (docs/space-apps.md; the "places" model): ONE
  // field answering one question — where can this app live? Any subset of
  // ["you", "chat", "space"]; [] = host-mounted/utility (never instantiable).
  // Legacy declarations still normalize into it here, then drop (see
  // normalizePlaces) — downstream code reads `places` (+ the orthogonal
  // `listed` and `quiet`), never a capability flag.
  normalizePlaces(app);
  // The app's namespace drives its event-type and CSS-class prefixes. It defaults
  // to `name` (the historical convention), so an app that declares nothing keeps
  // behaving exactly as before; app.ns is the resolver render/commands reach via
  // ctx.ev / ctx.cls. The module-level namespace() gives the same thing for the
  // `events` map keys, which are evaluated before this app object exists.
  app.namespace = app.namespace || app.name;
  app.ns = namespace(app.namespace);
  // Normalise each command to { run, desc, args } so a bare handler function and
  // the richer {run,desc,args} form both work — desc/args feed the "/" typeahead.
  app.commands = normalizeCommands(app.commands);
  // Wire types (events) are registered in typeOwner, so anything a member posts
  // can reach them. hostEvents fold identically but are HOST-ONLY: never
  // registered, so no wire payload can trigger them — for state mutations the
  // server enforces elsewhere (chat's react/edit/delete) that a member must not
  // be able to spoof by posting a typed message.
  app.types = Object.keys(app.events || {});
  // Which of the app's events MERIT a notification (see eventNotifies). Short
  // names namespace like ctx.ev, so `notifies: ["add"]` reads the same way the
  // events map is written; a full type passes through unchanged.
  if (Array.isArray(app.notifies)) app.notifies = app.notifies.map((t) => app.ns.ev(t));
  app.reduce = makeReducer({ ...(app.hostEvents || {}), ...(app.events || {}) }, app.initialState);
  apps.push(app);
  for (const t of app.types) typeOwner.set(t, app);
  // Local commands stay off the global registry — they resolve per-thread, via
  // the owning app (see parseCommand), so "/add" can mean different things in
  // different app-threads and never collides across apps. A global command
  // NEVER overwrites an existing owner: the untrusted path (member apps)
  // already rejects a taken name up front (commandTakenBy, sandbox.js), and
  // this is the backstop so no future entry point can silently shadow a
  // built-in the way the missing collision check once let a crafted blob
  // claim "/todo". First registration wins; a clash is logged, not honoured.
  for (const [name, c] of Object.entries(app.commands)) {
    if (c.local) continue;
    if (commandOwner.has(name)) {
      console.error(`command ${name} already owned by "${(commandOwner.get(name) || {}).name}" — "${app.name}" does not override it`);
      continue;
    }
    commandOwner.set(name, app);
  }
  injectStyles(app.name, app.styles);
  return app;
}

// normalizePlaces: every app leaves here with a concrete `places` array and a
// concrete `listed`, and with the LEGACY placement fields gone. The old
// generations — the capability flags (personal / groupCapable / spaceCapable)
// and the `scope` enum before them (#405) — are still ACCEPTED as input,
// permanently: member-app manifests are stored, encrypted user content that
// can never be migrated, so a deployed app declaring `groupCapable: true`
// must keep working forever. But they are input-only — normalized into
// `places` and then DELETED — so the rest of the codebase reads exactly one
// placement vocabulary and a stale flag can never disagree with it.
function normalizePlaces(app) {
  if (!Array.isArray(app.places)) {
    if (app.scope !== undefined) {
      // The oldest generation: "personal" | "system" ("shared" — the ambient
      // panel — died with #405; nothing can declare it anymore).
      if (app.personal === undefined) app.personal = app.scope === "personal";
      if (app.listed === undefined) app.listed = app.scope !== "system";
    } else if (app.personal === undefined && app.groupCapable === undefined && app.spaceCapable === undefined && app.listed === undefined) {
      app.personal = true; // declaring nothing has always meant the personal archetype
    }
    app.places = [
      ...(app.personal ? ["you"] : []),
      ...(app.groupCapable ? ["chat"] : []),
      ...(app.spaceCapable ? ["space"] : []),
    ];
  }
  if (app.listed === undefined) app.listed = app.places.length > 0;
  delete app.personal;
  delete app.groupCapable;
  delete app.spaceCapable;
  delete app.scope;
}

function normalizeCommands(cmds) {
  const out = {};
  for (const [name, v] of Object.entries(cmds || {})) {
    out[name] =
      typeof v === "function"
        ? { run: v, desc: "", args: "", local: false }
        : { run: v.run, desc: v.desc || "", args: v.args || "", local: !!v.local };
  }
  return out;
}

// makeReducer turns an events map + initialState factory into a fold function
// (state, event) → state. It seeds the empty state on the first event, dispatches
// each event to its handler by type, and returns state UNCHANGED for any type the
// app doesn't handle — so an app never writes a `default` case (the usual place a
// fold silently goes wrong). Handlers must be pure: return new state, never mutate
// the old (two devices fold the same events and must converge) — the collection
// helpers below make that the easy path.
function makeReducer(events, initialState) {
  const seed = typeof initialState === "function" ? initialState : () => initialState || {};
  return (state, event, meta) => {
    const s = state === undefined ? seed() : state;
    const handler = events[event.type];
    // The 4th arg is a minimal identity ctx: some folds derive per-user state
    // (chat.reaction's mine flag is uid === ctx.me). Only identity — a reducer
    // must stay pure, so no emit/schedule/getState here.
    return handler ? handler(s, event, meta || {}, { me: currentUser, meName: currentUserName }) : s;
  };
}

// ---- collection helpers: immutable list ops for reducers ----------------
// Most apps fold into a list of { id, … } items. These three encode the two
// invariants a hand-written reducer keeps getting subtly wrong: every op returns
// a NEW array (never mutate prior state), and addItem is idempotent (an item id
// already present is a no-op — the message window is re-folded on every thread
// reopen, so the same add MUST NOT duplicate). Build a list reducer from these
// and it's correct by construction; sort the result freely, it's always a copy.
export function addItem(list, item) {
  return list.some((i) => i.id === item.id) ? list.slice() : [...list, item];
}
export function updateItem(list, id, patch) {
  return list.map((i) => (i.id === id ? { ...i, ...patch } : i));
}
export function removeItem(list, id) {
  return list.filter((i) => i.id !== id);
}
// moveItemAfter repositions an item to immediately follow `after` ("" = the
// list's start). Unknown id or unknown anchor = a no-op (the anchor may have
// been removed concurrently) — the same rule the schema engine's `move` fold
// op pins, so the hand-written and schema folds stay twins.
export function moveItemAfter(list, id, after) {
  const from = list.findIndex((i) => i.id === id);
  if (from < 0) return list.slice();
  const next = list.slice();
  const [moved] = next.splice(from, 1);
  let to = 0;
  if (after) {
    const anchor = next.findIndex((i) => i.id === after);
    if (anchor < 0) return list.slice();
    to = anchor + 1;
  }
  next.splice(to, 0, moved);
  return next;
}

// How long a just-completed item lingers in place (struck-through, with a
// countdown ring, still undoable) before it tucks into the "completed" section.
export const DONE_GRACE_MS = 6000;

// partitionByGrace splits items into { active, grace, archived } by a completion
// timestamp (`doneAtOf(item)` — falsy = not done). A done item is in `grace`
// while it's younger than graceMs (shown in place, undoable), then `archived`
// (tucked away). This is the whole "linger then drop off" rule, kept PURE and in
// the RENDER — the reducer only records doneAt, so the fold stays deterministic
// (a timer never mutates state); the UI derives the buckets from the clock and
// re-derives on a tick. Order within each bucket is the input order (callers sort).
export function partitionByGrace(items, doneAtOf, now, graceMs = DONE_GRACE_MS) {
  const active = [];
  const grace = [];
  const archived = [];
  for (const it of items || []) {
    const d = doneAtOf(it) || 0;
    if (!d) active.push(it);
    else if (now - d < graceMs) grace.push(it);
    else archived.push(it);
  }
  return { active, grace, archived };
}

// ---- keyedList: incremental DOM reconciliation for list surfaces ---------
// Renders `items` into `el`, reusing existing DOM nodes by key: unchanged items
// keep their exact nodes (scroll position, focus, loaded images survive), new
// items are built, removed items leave, and an item whose `rev` changed is
// re-rendered in place. The container must be fully managed by keyedList —
// don't append other children to it. Pair with `incremental: true` so the
// framework doesn't wipe the container between renders.
//   keyedList(el, items, {
//     key:    (item) => string      — stable identity
//     rev:    (item) => any         — rebuild the item when this changes (optional)
//     srev:   (item) => any         — a "soft" rev: when it changes but `rev` doesn't,
//                                     update() patches the node in place (optional)
//     update: (node, item) => void  — reconcile a retained node's soft parts without
//                                     rebuilding it, keeping loaded images/embeds (optional)
//     render: (item) => Node        — build one item's DOM
//   })
// The rev/srev split keeps expensive, stateful subtrees (a decrypted image, a
// playing embed) alive across changes that only touch peripheral chrome: bump
// `rev` for a content change (full rebuild), but move a peripheral signal into
// `srev` and reconcile it in update() so the node itself is never re-rendered.
export function keyedList(el, items, opts) {
  const { key, render, rev = () => "", srev = () => "", update } = opts;
  const existing = new Map();
  for (const child of [...el.children]) {
    if (child.dataset && child.dataset.k !== undefined) existing.set(child.dataset.k, child);
  }
  let cursor = null; // the last placed node; the next item belongs right after it
  for (const item of items) {
    const k = String(key(item));
    const r = String(rev(item));
    const sr = String(srev(item));
    let node = existing.get(k);
    existing.delete(k);
    if (node && node.dataset.rev !== r) {
      const fresh = render(item);
      fresh.dataset.k = k;
      fresh.dataset.rev = r;
      fresh.dataset.srev = sr;
      node.replaceWith(fresh);
      node = fresh;
    } else if (!node) {
      node = render(item);
      node.dataset.k = k;
      node.dataset.rev = r;
      node.dataset.srev = sr;
    } else if (update && node.dataset.srev !== sr) {
      // Retained node, hard rev unchanged: patch only its soft parts in place —
      // never a rebuild, so any loaded image / live embed inside it survives.
      update(node, item);
      node.dataset.srev = sr;
    }
    const want = cursor ? cursor.nextSibling : el.firstChild;
    if (node !== want) el.insertBefore(node, want);
    cursor = node;
  }
  for (const gone of existing.values()) gone.remove();
}

// appByName / personalApps let shell.js render an app by id and list the apps a
// user can start (the "Apps" section of the New-chat dialog).
export function appByName(name) {
  return apps.find((a) => a.name === name) || null;
}
export function personalApps() {
  return apps.filter((a) => a.places.includes("you"));
}
// Every user-visible app, for the Apps sheet's directory view — including
// personal-only ones, so "why can't I add X here?" has a discoverable answer
// (the placeNote / inferred reason rendered on unsupported places).
export function listedApps() {
  return apps.filter((a) => a.listed);
}

// appIsQuiet: does this app opt out of forcing its thread into view on mere
// activity (see `quiet` in defineApp's doc comment, and issue #227)? Pure
// lookup by app name so both the create-time and the reopen-on-activity call
// sites in shell.js share one answer.
export function appIsQuiet(name) {
  const app = name && appByName(name);
  return !!(app && app.quiet);
}

// appCatalogReport serializes the registered-app catalogue for the NATIVE
// shell — the app-host protocol (docs/native-apps.md). The native apps can't
// execute app JS, so this page (which just did, across all three tiers:
// built-in, admin custom, member) reports every app's manifest facts as plain
// JSON: identity, places, presentation, and commands. That one report is what
// lets native drive its registry, pickers, surface routing, and composer
// typeahead for ANY app with zero per-app native code. Plain data only — a
// WKWebView evaluateJavaScript call returns it directly.
export function appCatalogReport() {
  return apps.map((app) => ({
    name: app.name,
    title: app.title || app.name,
    glyph: app.glyph || "▦",
    blurb: app.blurb || "",
    places: [...app.places],
    listed: !!app.listed,
    quiet: !!app.quiet,
    member: !!app.memberApp,
    // Native chrome (docs/icons.md): the SF Symbols name / vendored template
    // asset iOS and Mac render for this app — declared HERE, in the app's own
    // spec beside its web `logo`, so no native table has to be kept in step.
    // "" = none: the app's emoji glyph is its face everywhere.
    symbol: app.symbol || "",
    mark: app.mark || "",
    // Some apps (board) gate their visible content behind an "open" event
    // rather than rendering the moment they're added — the add flow fires it
    // right after the install lands (installGroupApp), and native add paths
    // must do the same or the app sits silently present but empty.
    openEvent: app.openEvent || "",
    // The connected-service gate ("" = ungated): DNSimple's app only
    // "installs" once you've linked DNSimple — the pickers hide gated apps
    // until /api/connected lists the service (newchat.js matchingApps).
    requiresService: app.requiresService || "",
    // Whether the app HAS an openable surface (a render) — command-only apps
    // (gif) get no sidebar/space-band row anywhere, native included.
    surface: typeof app.render === "function",
    // The presentation contract, pre-answered (same rules as appWantsChatView
    // / appChatOnly / appDefaultView) so native never re-derives it: companion
    // = has a Chat view; chatOnly = ONLY a Chat view; otherwise no companion
    // means the app's render takes over the whole surface.
    companion: typeof app.chatMessage === "function",
    chatOnly: !!(typeof app.chatMessage === "function" && app.chatOnly),
    chatReadOnly: !!app.chatReadOnly,
    defaultView: app.defaultView === "chat" || app.defaultView === "interface" ? app.defaultView : "split",
    defaultCommand: app.defaultCommand && app.commands[app.defaultCommand] ? app.defaultCommand : "",
    commands: Object.entries(app.commands).map(([name, c]) => ({
      name,
      desc: c.desc || "",
      args: c.args || "",
      local: !!c.local,
    })),
  }));
}

// appWantsChatView decides how a personal app-thread presents. An app that
// implements chatMessage(event) — the hook projecting its events into chat
// bubbles / action lines — opts into the COMPANION view: a Chat conversation of
// the thread alongside its Interface, toggled in the header (the To-do / Reminders
// experience). An app WITHOUT chatMessage TAKES OVER the thread's full surface:
// its render() is the whole thread, no chat view and no toggle (the original
// full-pane model). "Wants a chat view" and "knows how to project into chat" are
// the same fact, so companion stays opt-in and never mandatory — see CLAUDE.md.
//
// 🤖 That rule holds with NO exceptions because feed projection is its own
// hook: an app that wants its events narrated in a GROUP chat's feed without
// ever growing a Chat view of its own private thread (the Vault) implements
// groupFeedMessage(event) INSTEAD of chatMessage — see foldGroupAppEventBubble
// (shell.js), which prefers it and falls back to chatMessage(event,
// { group: true }) so a companion app projects into groups with one hook.
// (This replaced the old `groupChatOnly` flag, whose name pointed at the
// group when its one effect was here, on the you-place presentation.)
export function appWantsChatView(name) {
  const app = appByName(name);
  return !!(app && typeof app.chatMessage === "function");
}

// appDefaultView is the view a companion app-thread opens in when the user
// hasn't picked one this session: "split" unless the app says otherwise. An
// interface-first companion (the Admin app — a settings panel whose chat is a
// read-only notice stream) declares `defaultView: "interface"` so it opens as
// the app, with the conversation one toggle away.
export function appDefaultView(name) {
  const app = appByName(name);
  const v = app && app.defaultView;
  return v === "chat" || v === "interface" ? v : "split";
}

// appChatReadOnly: the owning app declares its Chat view is a read-only stream
// (`chatReadOnly: true`) — the app posts into it, the user doesn't. The chat
// app hides its composer for these threads (like the native embed, where the
// shell owns the composer). Keyed by thread so chat.js can ask about the one
// it's rendering.
export function appChatReadOnly(threadId) {
  const app = threadOwnerApp(threadId);
  return !!(app && app.chatReadOnly);
}

// appChatOnly is the third presentation: a companion that is ONLY its chat view
// (chatMessage projections, no Interface, no view toggle). For app-threads that
// are purely a conversation — the setup thread, whose old progress card the
// Admin panel superseded.
export function appChatOnly(name) {
  const app = appByName(name);
  return !!(app && typeof app.chatMessage === "function" && app.chatOnly);
}

// ---- group-scoped apps ----------------------------------------------------
//
// A `groupCapable: true` personal app (To-do) can ALSO be added to a group
// chat, where ONE shared instance runs for everyone: its events post into the
// GROUP thread's encrypted log, so every member folds the same state — the same
// events, the same reducer, a different thread. Nothing else changes: the fold,
// snapshots, scheduling, and live delivery are already per-thread.
//
// Which apps a group has added is itself fold state, from wire events in the
// group's own log — so it syncs to every member, survives via snapshots, and
// the server never learns which app was added (or that one was). Any member can
// add or remove one, like adding people; both acts show as action lines.
// ONE registry app for every shared place (phase 3 of the places model): which
// apps a container has is fold state in THAT container's log — a group
// thread's for "this chat", the space thread's for "everyone" — so the server
// never learns which apps live where. The event families stay the legacy wire
// types (`groupapps.*` in group logs, `spaceapps.*` in the space log) FOREVER:
// logs are immutable and old clients still fold them, so the unification is in
// the fold, not the wire. This is the one sanctioned exception to "prefix
// event types with your app name" — the registry owns both families as
// aliases. Item shapes stay exactly what the per-family vectors pin
// (test/event-vectors/{groupapps,spaceapps}.json): group items {id, by, ts},
// space items {id, by, uid, ts} — uid feeds the admins-only install policy.
export const installsApp = defineApp({
  name: "installs",
  title: "Apps",
  glyph: "▦",
  places: [], // a registry, not a surface — lives nowhere, never listed, never given a panel
  initialState: () => ({ apps: [] }),
  events: {
    // The item id IS the app name, so re-adding is idempotent (addItem dedupes)
    // and a remove needs no lookup. Unknown app names fold fine — they just
    // don't surface until a client that knows the app reads the state (see
    // groupAppsFor / spaceAppsFor), so old and new clients converge.
    "groupapps.add": (s, e) =>
      typeof e.app === "string" && e.app ? { apps: addItem(s.apps, { id: e.app, by: e.name || "", ts: e.ts || 0 }) } : s,
    "groupapps.remove": (s, e) => ({ apps: removeItem(s.apps, e.app) }),
    "spaceapps.add": (s, e) =>
      typeof e.app === "string" && e.app
        ? { apps: addItem(s.apps, { id: e.app, by: e.name || "", uid: e.uid || "", ts: e.ts || 0 }) }
        : s,
    "spaceapps.remove": (s, e) => ({ apps: removeItem(s.apps, e.app) }),
  },
  // Adding or removing an app is a visible act in the CONVERSATION only for a
  // chat's own copies — the group fold prefixes the actor ("Ciara added To-do
  // to this chat"). Space events project nothing: the space thread has no chat
  // view; the Apps sheet's "Added for everyone by …" line is their record.
  // groupFeedMessage, not chatMessage: the registry has no thread of its own,
  // so this hook exists ONLY to narrate group feeds — and chatMessage's
  // meaning is "grow a Chat view" (appWantsChatView).
  groupFeedMessage(e) {
    const title = (appByName(e.app) || {}).title || e.app || "an app";
    if (e.type === "groupapps.add") return { text: `added ${title} to this chat`, action: true };
    if (e.type === "groupapps.remove") return { text: `removed ${title} from this chat`, action: true };
    return null;
  },
  // The sidebar line for a chat where an app was just added/removed.
  preview(e) {
    const title = (appByName(e.app) || {}).title || e.app || "an app";
    if (e.type === "groupapps.add") return `${e.name || "Someone"} added ${title}`;
    if (e.type === "groupapps.remove") return `${e.name || "Someone"} removed ${title}`;
    return null;
  },
});
// Back-compat names (tests, older call sites): both registries ARE the one app.
export const groupAppsApp = installsApp;

// ---- space-wide apps -------------------------------------------------------
//
// A `spaceCapable: true` app can be installed FOR THE WHOLE SPACE: one shared
// instance whose events and state live in the hidden, all-members SPACE THREAD
// (docs/space-apps.md), so the app — its commands, its data — is available in
// every chat without anyone adding it anywhere. This is the groupapps model one
// level up: which apps the space has installed is itself fold state, from wire
// events in the space thread's log, so it syncs to every member, survives via
// snapshots, and the server never learns which app was installed (or that one
// was). Any member can install or remove one, attributed by name.
export const spaceAppsApp = installsApp;

// The space thread backing space-wide installs. shell.js injects a SYNC getter
// (the thread's id, or null until it's been fetched/created and its key
// unwrapped) plus an ASYNC find-or-create resolver used by installs — creation
// needs the instance key and a server round-trip, which live in the host.
let spaceThreadFn = null;
export function setSpaceThread(fn) {
  spaceThreadFn = fn;
}
export function spaceThreadId() {
  return (spaceThreadFn && spaceThreadFn()) || null;
}
let spaceThreadResolver = null; // () → Promise<threadId | null>
export function setSpaceThreadResolver(fn) {
  spaceThreadResolver = fn;
}

// The space-install policy (docs/space-apps.md § controls): a plaintext admin
// setting — "who may add apps for everyone: everyone (default) / admins".
// shell.js injects { adminsOnly, canInstall, adderOK(uid) }. Enforced twice,
// both client-side (the registry is E2EE — the server can't referee): the Add
// affordances hide/refuse for non-admins, and spaceAppsFor filters at READ
// time, treating installs by non-admin adders as inert while the policy says
// admins-only. Read-time (not fold-time) keeps folds deterministic and makes
// the policy reversible — flip it back and those installs reappear. Items
// folded before uids were recorded are grandfathered.
let spaceInstallPolicyFn = null;
export function setSpaceInstallPolicy(fn) {
  spaceInstallPolicyFn = fn;
}
function spaceInstallPolicy() {
  return (spaceInstallPolicyFn && spaceInstallPolicyFn()) || { adminsOnly: false, canInstall: true, adderOK: () => true };
}

// The apps a member could install for the whole space — feeds the Apps sheet.
export function spaceCapableApps() {
  return apps.filter((a) => a.places.includes("space"));
}

// The apps INSTALLED for the space: the space thread's folded spaceapps state,
// resolved against the registry and filtered to actually-space-capable apps —
// a hostile or stale add naming anything else stays inert (groupAppsFor's rule).
export function spaceAppsFor() {
  const tid = spaceThreadId();
  if (!tid) return [];
  const s = appStateFor(tid, "installs");
  if (!s || !Array.isArray(s.apps)) return [];
  const policy = spaceInstallPolicy();
  const out = [];
  for (const it of s.apps) {
    const a = it && appByName(it.id);
    if (!a || !a.places.includes("space")) continue;
    // Admins-only policy: a non-admin's install is inert while it holds.
    if (policy.adminsOnly && it.uid && !policy.adderOK(it.uid)) continue;
    out.push(a);
  }
  return out;
}

// Who installed a space app, for the sheet's attribution line ({by, ts} or
// null). Same read-time filter as spaceAppsFor: an inert registry entry (an
// unknown or non-space-capable name) is not an install, so it has no installer.
export function spaceAppInfo(name) {
  const a = appByName(name);
  if (!a || !a.places.includes("space")) return null;
  const tid = spaceThreadId();
  const s = tid && appStateFor(tid, "installs");
  const it = s && Array.isArray(s.apps) && s.apps.find((x) => x && x.id === name);
  if (!it) return null;
  // The same read-time policy filter spaceAppsFor applies: while installs
  // are admins-only, a non-admin's add is inert for routing — attribution
  // must not report "Installed by …" for an install every other surface
  // suppresses.
  const policy = spaceInstallPolicy();
  if (policy.adminsOnly && it.uid && !policy.adderOK(it.uid)) return null;
  return { by: it.by || "", ts: it.ts || 0 };
}

// instanceThread resolves THE routing sentence — "a command acts on the
// nearest copy of its app": the app's own thread, then this chat's instance,
// then the space's, then your personal thread (created on first use). One
// truth for commands and mentions; the widget bar mirrors the same order
// synchronously (shell.js renderGroupAppPane). Returns null when no copy is
// reachable (e.g. keys still syncing).
export async function instanceThread(app, activeThreadId, opts = {}) {
  if (opts.local || threadOwnerApp(activeThreadId) === app) return activeThreadId;
  if (groupAppsFor(activeThreadId).some((a) => a.name === app.name)) return activeThreadId;
  // An UNLISTED space app is IMPLICITLY space-placed. `listed:false` means it is
  // not user-instantiable — it has no Add button — so there is no install event
  // to gate on, and its one shared copy simply IS the space's, mirroring the
  // space thread's own implicit membership. Resolve (minting the thread on first
  // use) rather than falling through to `return activeThreadId` below, which
  // would land the app's data in whatever conversation the member happened to be
  // typing in — readable by that chat's members and in the wrong log forever.
  // Such an app addresses the chat through the host, not ctx: ctx.panel already
  // opens where you typed (see runCommand), and posting content there is a
  // host doorway's job (gif's `post`) — "app data lives space-wide, conversation
  // content stays under the conversation's own key" (docs/space-apps.md).
  if (app.places.includes("space") && !app.listed) return spaceThreadId() || (spaceThreadResolver ? await spaceThreadResolver() : null);
  if (app.places.includes("space") && spaceAppsFor().some((a) => a.name === app.name)) return spaceThreadId();
  if (app.places.includes("you")) return resolveAppThread ? await resolveAppThread(app.name) : null;
  return activeThreadId;
}

// installSpaceApp emits the spaceapps.add for `app`, creating the space thread
// on first use (the resolver mints its key wrapped under the instance key).
// Returns true when the install event was sent (or the app was already
// installed) — shared by the Apps sheet and the "@everyone" command flag.
export async function installSpaceApp(app) {
  if (!spaceInstallPolicy().canInstall) return false;
  if (spaceAppsFor().some((a) => a.name === app.name)) return true;
  const tid = spaceThreadResolver ? await spaceThreadResolver() : null;
  if (!tid) return false;
  return emitAppEvent(tid, { type: "spaceapps.add", app: app.name });
}

// installGroupApp emits the groupapps.add for `app` in `threadId`. Returns
// true when the install event was sent (or the app was already added) —
// shared by both Apps sheets (legacy + places UI) so every doorway that adds
// a shared app to a chat behaves the same. Some apps (board) gate their own
// visible content behind a separate "open" event rather than rendering
// something the moment they're added (see board.js's `openEvent` doc
// comment) — for those, fire that event too, right after the add lands, so
// the app is actually visible instead of silently present but empty.
export async function installGroupApp(threadId, app) {
  if (groupAppsFor(threadId).some((a) => a.name === app.name)) return true;
  if (!(await emitAppEvent(threadId, { type: "groupapps.add", app: app.name }))) return false;
  if (app.openEvent) await emitAppEvent(threadId, { type: app.openEvent });
  return true;
}

// The apps a user could add to a group — feeds the "Add apps" picker.
export function groupCapableApps() {
  return apps.filter((a) => a.places.includes("chat") && a.render);
}

// The apps ADDED to a group thread: the thread's folded groupapps state,
// resolved against the registry and filtered to apps that are actually
// group-capable — a hostile or stale add naming anything else stays inert.
export function groupAppsFor(threadId) {
  const s = appStateFor(threadId, "installs");
  if (!s || !Array.isArray(s.apps)) return [];
  const out = [];
  for (const it of s.apps) {
    const a = it && appByName(it.id);
    if (a && a.places.includes("chat") && a.render) out.push(a);
  }
  return out;
}

// isAppType reports whether some app owns this payload type — i.e. this message
// is an app event to fold, not a chat bubble to render.
export function isAppType(type) {
  return type != null && typeOwner.has(type);
}

// appForType returns the app owning a wire event type, or null — for a host
// that already holds a decrypted event and needs its app (e.g. to project it
// into a group conversation) without re-deriving ownership itself.
export function appForType(type) {
  return (type != null && typeOwner.get(type)) || null;
}

// ---- per-thread state: threadId → (appName → reducerState) --------------

const store = new Map();
const foldedIds = new Map(); // threadId → Map(appName → Set(server message id) folded)
const seededUpTo = new Map(); // threadId → snapshot horizon (see seedThread)
const maxFolded = new Map(); // threadId → highest server message id folded
const dirty = new Set(); // threads with folded state newer than the last snapshot

function threadStore(threadId) {
  let m = store.get(threadId);
  if (!m) {
    m = new Map();
    store.set(threadId, m);
  }
  return m;
}

// ---- render teardown: ctx.interval / ctx.onCleanup ----------------------
// A render can start things that outlive the DOM it built — chiefly a ticker
// (setInterval). Rather than have each app stash a timer on a node and clear it
// by hand, the framework tracks per-(thread,app) cleanups: they run before the
// surface is redrawn and when the thread is reset. Keyed so two apps or two
// threads never clear each other's.
const cleanups = new Map(); // "threadId appName" → fn[]
function cleanupKey(threadId, appName) {
  return threadId + " " + appName;
}
function addCleanup(threadId, appName, fn) {
  const k = cleanupKey(threadId, appName);
  let arr = cleanups.get(k);
  if (!arr) cleanups.set(k, (arr = []));
  arr.push(fn);
}
function runCleanups(threadId, appName) {
  const fns = cleanups.get(cleanupKey(threadId, appName));
  if (!fns) return;
  cleanups.delete(cleanupKey(threadId, appName));
  for (const fn of fns) {
    try {
      fn();
    } catch {}
  }
}

// resetThread drops a thread's folded state (and the folded-id set) so its window
// can be re-folded from scratch — called before a fresh feed build (openThread).
// It also runs any pending render cleanups for the thread (e.g. stops tickers).
export function resetThread(threadId) {
  store.delete(threadId);
  foldedIds.delete(threadId);
  seededUpTo.delete(threadId);
  maxFolded.delete(threadId);
  dirty.delete(threadId);
  for (const app of apps) runCleanups(threadId, app.name);
}

// ---- state snapshots: fold state that outlives the message window --------
// The fold's source of truth is the encrypted event log, but the client only
// holds a window of it (the last ~100 messages). A snapshot is the folded state
// as of message id `upTo`, saved encrypted to the server (thread_state) and
// loaded on open: seed the snapshot, then fold only events NEWER than upTo.
// Because folds are pure and deterministic, snapshot + newer events ≡ folding
// the whole history — nothing is lost when old events fall out of the window.

// seedThread installs a loaded snapshot: per-app states plus the horizon it
// covers. Events with meta.id <= upTo are already inside it, so foldEvent skips
// re-reducing them.
//
// The snapshot at `upTo` is the AUTHORITATIVE floor for a thread's state, so we
// install it even when the thread already carries folded state. The old code
// skipped a re-seed ("a thread that already has state keeps it"), which lost data
// in a race: openThread does resetThread(id) then `await seedAppState(id)`, and a
// live app event arriving during the snapshot-load await folds into store[id]
// first. Returning early then dropped every item the interim events don't re-cover,
// and — because maxFolded had advanced to the interim id — persisted that truncated
// state at an advanced horizon, after which foldInto's `mid <= upTo` skip drops the
// pre-horizon history forever (it never self-heals).
//
// So reinstall the snapshot as the base and clear the forward-fold bookkeeping:
// below-horizon interim folds are superseded by the snapshot, and ABOVE-horizon
// interim events are restored by the caller's catch-up (seedAppState re-reads
// everything after upTo immediately after this). That restore is load-bearing —
// seedThread's only caller runs that catch-up; a future caller that seeds WITHOUT
// one would silently drop interim events. Clearing foldedIds/maxFolded is safe
// because dedupe is an optimization, not the correctness boundary: every reducer is
// idempotent by entity id (Invariant #1), so re-folding the interim + window events
// converges. Clearing maxFolded + dirty also closes the second half of the bug — a
// debounced save firing between seed and catch-up can no longer anchor base-only
// state at the interim horizon.
export function seedThread(threadId, states, upTo) {
  const m = new Map();
  for (const [app, state] of Object.entries(states || {})) m.set(app, state);
  // Registry unification shim: snapshots written before the one `installs`
  // registry hold its state under the legacy per-family keys ("groupapps" in
  // group threads, "spaceapps" in the space thread — a thread only ever has
  // one). Seed the unified key from them so the horizon skip stays sound; the
  // next snapshot save writes "installs" and the legacy key ages out.
  if (!m.has("installs")) {
    const legacy = m.get("groupapps") || m.get("spaceapps");
    if (legacy) m.set("installs", legacy);
  }
  store.set(threadId, m);
  seededUpTo.set(threadId, upTo || 0);
  foldedIds.delete(threadId);
  maxFolded.delete(threadId);
  dirty.delete(threadId);
}

// takeSnapshot returns { states, upTo } when the thread has folded anything new
// since the last snapshot/seed, else null. Taking it marks the thread clean; the
// caller is expected to save it (a failed save just means the next fold re-dirties).
export function takeSnapshot(threadId) {
  if (!dirty.has(threadId)) return null;
  const upTo = Math.max(maxFolded.get(threadId) || 0, seededUpTo.get(threadId) || 0);
  if (!upTo) return null; // only events with real server ids can anchor a snapshot
  dirty.delete(threadId);
  const states = {};
  for (const [name, state] of threadStore(threadId)) {
    const a = appByName(name);
    if (a && a.snapshot === false) continue; // log-backed apps (chat) never snapshot
    states[name] = state;
  }
  return { states, upTo };
}

// After a fold changes state, tell the host (shell.js) so it can persist a fresh
// snapshot. Debounced per thread: bursts of events (catch-up) save once.
let stateSaver = null; // (threadId) => void — host loads takeSnapshot itself
export function setStateSaver(fn) {
  stateSaver = fn;
}
const saveTimers = new Map();
function scheduleSnapshotSave(threadId) {
  if (!stateSaver || typeof setTimeout === "undefined") return;
  clearTimeout(saveTimers.get(threadId));
  saveTimers.set(
    threadId,
    setTimeout(() => {
      saveTimers.delete(threadId);
      stateSaver(threadId);
    }, 3000),
  );
}

export function appStateFor(threadId, appName) {
  return threadStore(threadId).get(appName);
}

// installMemberAppState swaps a sandboxed member app's frame-reported fold in
// as the proxy's value (sandbox.js; docs/member-apps.md). The proxy's store
// state is { v, vUpTo, pend }: `v` is the app's real folded state as reported
// by its sandbox frame through message id `vUpTo`, `pend` the events queued
// since. The swap is horizon-neutral — v+trimmed-pend represents exactly the
// same fold as before, just pre-reduced — so it deliberately does NOT touch
// maxFolded/foldedIds; it only re-dirties the thread so the snapshot debounce
// persists the compacted form. Gated on the memberApp marker: this doorway
// exists for sandbox proxies alone.
export function installMemberAppState(threadId, appName, value, upTo, chat) {
  const app = appByName(appName);
  if (!app || !app.memberApp) return;
  const states = threadStore(threadId);
  const prev = states.get(appName) || {};
  // Monotonic horizon only: a second frame (e.g. a transient command frame that
  // briefly coexists with the thread's visible one) can report an OLDER horizon
  // than the store already holds; applying it would regress `v` to an earlier
  // fold while the trim below drops the intervening pend. Ignore stale reports —
  // the live frame's next report (and reseed on reopen) is authoritative.
  if ((prev.vUpTo || 0) > (upTo || 0)) return;
  const pend = (prev.pend || []).filter((p) => p && p.meta && p.meta.id > upTo);
  // Preserve `lost`: it records that a MAX_PEND overflow permanently dropped
  // events (sandbox.js queueEvent), and the frame — which doesn't know about
  // it — must not wipe it on its next state report, or the "missing items"
  // warning vanishes and the lossy snapshot propagates silently.
  // `chat` (companion projections) is snapshotted alongside so the Chat view
  // survives the message window; keep the previous value when not reported.
  states.set(appName, {
    v: value,
    vUpTo: upTo || 0,
    pend,
    chat: chat !== undefined ? chat : prev.chat,
    lost: prev.lost,
  });
  dirty.add(threadId);
  scheduleSnapshotSave(threadId);
}

// memberCtx builds a host ctx bound to a thread for a sandbox proxy — used by
// sandbox.js for an off-thread command's transient logic frame, where no
// render() supplied one. Same emit/schedule/etc. transports every app ctx has.
export function memberCtx(threadId, app) {
  return makeCtx(threadId, app);
}

// foldEvent routes a decrypted app-event payload into its owning app's reducer and
// stores the new state. Returns the owning app (so the caller can refresh its
// surface / render an inline line), or null if no app owns the type OR this exact
// message was already folded. Dedup is keyed on the unique server message id
// (meta.id): the message window gets re-read on every thread re-open (catch-up),
// so folding MUST be idempotent — otherwise each reopen re-adds every item.
// An event at or below the thread's snapshot horizon is already inside the seeded
// state — it's recognised (the app is returned, so e.g. its inline line renders)
// but not re-reduced. That skip only applies to snapshotting apps: a snapshot
// never contains a snapshot:false app's state, so its events below another
// app's horizon must still fold.
export function foldEvent(threadId, event, meta) {
  const app = typeOwner.get(event.type);
  if (!app || !app.reduce) return null;
  return foldInto(threadId, app, event, meta);
}

// optimisticFold shows a just-emitted event immediately — a LOCAL echo folded
// before the server round-trips it back — so a send lands in the UI with no
// network wait (and, for a drawing, no flash of the line vanishing until the
// echo). It carries no server message id (meta.id): the fold-level de-dupe is
// skipped, and the AUTHORITATIVE echo (which does carry one) re-folds the same
// event to become the real record. That's only safe when the reducer is
// idempotent by the event's OWN id — the same property every reducer already
// needs, since the message window re-folds on every thread re-open — so an app
// opts in explicitly with `optimistic: true` rather than us assuming it. `_cid`
// (a client id shell.js tucks into the payload) rides back in the echo verbatim,
// so a surface can pair the pending copy with its confirmation. Chat is host-fed
// (chat.msg) and handled by shell.js directly.
export function optimisticFold(threadId, event, cid) {
  const app = typeOwner.get(event.type);
  if (!app || !app.reduce || !app.optimistic) return null;
  return foldInto(threadId, app, event, { cid, ts: event.ts, pending: true });
}

// foldHostEvent folds a HOST-SYNTHESIZED event into a named app, reaching its
// hostEvents handlers — the doorway shell.js uses to feed chat messages and
// server-enforced mutations (reactions, edits, deletes) into the chat app.
// Deliberately not reachable from wire payloads: foldEvent routes only by owned
// wire type, so a member can't spoof these by posting a typed message.
export function foldHostEvent(threadId, appName, event, meta) {
  const app = appByName(appName);
  if (!app || !app.reduce) return null;
  return foldInto(threadId, app, event, meta);
}

function foldInto(threadId, app, event, meta) {
  const mid = meta && meta.id;
  if (mid != null) {
    // De-dupe is PER APP, not per thread: one server message can legitimately fold
    // into two apps at once — e.g. an app-thread event folds into its owning app
    // (state) AND into the chat app (an action-line bubble). A per-thread set would
    // let the first fold "win" and silently drop the second.
    let byApp = foldedIds.get(threadId);
    if (!byApp) foldedIds.set(threadId, (byApp = new Map()));
    let seen = byApp.get(app.name);
    if (!seen) byApp.set(app.name, (seen = new Set()));
    if (seen.has(mid)) return null; // already folded this message into THIS app — skip (no dup)
    seen.add(mid);
    if (app.snapshot !== false && mid <= (seededUpTo.get(threadId) || 0)) return app; // inside the snapshot
  }
  const states = threadStore(threadId);
  const prev = states.has(app.name) ? states.get(app.name) : undefined;
  states.set(app.name, app.reduce(prev, event, meta || {}));
  // Post-fold hook (optional per app): lets a host-level script react to a
  // record landing from ANOTHER client — e.g. the setup flow re-deriving its
  // parked question when a second device answers it (apps/setup.js `folded`).
  // After the reduce, so state already reflects the event; a hook must never
  // break the fold.
  if (app.folded) {
    try { app.folded(threadId, event, meta || {}); } catch { /* hook-only failure */ }
  }
  if (mid != null && app.snapshot !== false) {
    maxFolded.set(threadId, Math.max(maxFolded.get(threadId) || 0, mid));
    dirty.add(threadId);
    scheduleSnapshotSave(threadId);
  }
  return app;
}

// ---- emit transport: how an app event reaches the wire ------------------
// shell.js owns the keys/socket, so it injects the transport rather than apps.js
// reaching into crypto/ws. transport(threadId, event) → Promise<boolean>.

let transport = null;
export function setEmitTransport(fn) {
  transport = fn;
}

// emitAppEvent lets a HOST-LEVEL script (the setup conversation) emit a typed
// event into a thread outside any app ctx — same transport, same encryption,
// same injected name/ts/uid. Apps themselves should keep using ctx.emit.
export function emitAppEvent(threadId, event) {
  return transport ? transport(threadId, event) : Promise.resolve(false);
}

// Scheduling: the server holds an encrypted "future message" and delivers it
// into the thread at the due time — it arrives exactly like any other event
// (folded, notified, pushed to closed apps), the server knowing only (thread,
// time). shell.js injects { schedule(threadId, event, whenMs) → Promise<sid>,
// cancel(sid) → Promise<boolean> } since it owns the keys and the token.
let schedTransport = null;
export function setScheduleTransport(t) {
  schedTransport = t;
}

// Ephemeral transport: relay-only delivery for presence traffic (typing, live
// cursors). The server fans the encrypted blob out to the thread's members and
// forgets it — never stored, never pushed, never folded. Receivers dispatch it
// to the owning app's `ephemeral(event, ctx)` hook via deliverEphemeral.
let ephemeralTransport = null;
export function setEphemeralTransport(fn) {
  ephemeralTransport = fn;
}

// deliverEphemeral hands a live relay-only event to its owning app's hook.
// Called by shell.js when an `ephemeral` frame arrives. Note: the sender gets its
// own echo too — a hook that shouldn't react to itself checks e.uid !== ctx.me.
export function deliverEphemeral(threadId, event) {
  const app = typeOwner.get(event && event.type);
  if (!app || !app.ephemeral) return;
  try {
    app.ephemeral(event, makeCtx(threadId, app));
  } catch {}
}

// shell.js injects: the current user's id (for per-user logic like "your vote"), a
// resolver that finds-or-creates the user's app-thread for a personal app, and a
// toast fn for the "filed into your list" confirmation.
let currentUser = null;
let currentUserName = null; // your screen name — the fallback for uid-less legacy messages
export function setCurrentUser(uid, name) {
  currentUser = uid;
  currentUserName = name || null;
}
// 🤖 currentUserId lets a `preview(event)` hook say "You" for the reader's own
// event — preview hooks take no ctx (they're pure `event => string`), so this
// is the one narrow door to "who's reading" outside a full ctx (see vault.js).
export function currentUserId() {
  return currentUser;
}
let resolveAppThread = null; // (appName) → Promise<threadId>
export function setAppThreadResolver(fn) {
  resolveAppThread = fn;
}
let toastFn = null;
export function setToast(fn) {
  toastFn = fn;
}
// The default bot an unknown-command reply is attributed to (Eleven). shell.js
// resolves it from the roster and returns { name, kind } (kind "ai"/"bot" → the
// badge) or null when there's no bot to name.
let defaultBotFn = null;
export function setDefaultBot(fn) {
  defaultBotFn = fn;
}
// Whether a thread has a bot member — so /help lists the bot's commands (/theme,
// …) only where a bot can actually answer them, exactly like the "/" typeahead.
// shell.js injects its threadHasBot. Absent (or no injection) → assume none.
let threadHasBotFn = null;
export function setThreadHasBot(fn) {
  threadHasBotFn = fn;
}
// Whether a thread is a GROUP chat — the surface that can host shared app
// instances ("@here", the Add-apps sheet). shell.js injects the kind lookup;
// absent (Node tests inject a stub, native embeds may not) → nothing is a group,
// so "@here" degrades to an explanatory reply, never a mis-filed event.
let threadIsGroupFn = null;
export function setThreadIsGroup(fn) {
  threadIsGroupFn = fn;
}
// The memory scratchpad's store (web/static/apps/memory.js): shell.js wires
// load/save closures that hold the thread keys and the session token, so the
// app file itself never touches crypto. load(threadId) → { memory, version };
// save(threadId, memory, version) → new version (throws on a 409 conflict).
let memoryStoreFns = null;
export function setMemoryStore(fns) {
  memoryStoreFns = fns;
}
export function getMemoryStore() {
  return memoryStoreFns;
}
// Which app OWNS a thread (a kind=="self" app-thread's app name, else null) —
// shell.js injects its threadApp lookup. This is what scopes local commands and
// the default command to the app's own thread. Absent → no thread is app-owned.
let threadOwnerFn = null;
export function setThreadOwner(fn) {
  threadOwnerFn = fn;
}
// The app object owning `threadId`, or null (not an app-thread / no injection).
function threadOwnerApp(threadId) {
  const name = threadOwnerFn ? threadOwnerFn(threadId) : null;
  return name ? appByName(name) : null;
}
// Open a thread — used ONLY by an action chip a command offers, never by the
// command itself (a command answers in place; leaving the context is the user's
// tap — see CLAUDE.md). shell.js injects openThread.
let openThreadFn = null;
export function setThreadOpener(fn) {
  openThreadFn = fn;
}
// Show an app INSTANCE — ctx.open's implementation, injected by shell.js.
// (appName, threadId) → reveal that copy where it legitimately lives: a
// personal app-thread opens as a thread, a chat copy's Interface pane opens
// beside the chat, a space copy opens its sidebar home. Never a raw thread
// navigation — the space thread has no chat surface to land on.
let instanceOpenFn = null;
export function setInstanceOpener(fn) {
  instanceOpenFn = fn;
}
// Privileged host capabilities an app can't perform itself because they need the
// session keypair, roster public keys, or fetch — all of which live in shell.js.
// Deliberately narrow. Currently just connected third-party services
// (docs/connected-services.md); shell.js injects the implementation.
let hostBridge = null;
export function setHostBridge(b) {
  hostBridge = b;
}
// Space info for Eleven's guided tour: a promise of { name, adminName, adminEmail }
// — the group name plus the optional administrator identity (a member-gated read).
// shell.js injects the fetch; absent or failing → the tour degrades to just a name.
let spaceInfoFn = null;
export function setSpaceInfo(fn) {
  spaceInfoFn = fn;
}
export function spaceInfo() {
  if (!spaceInfoFn) return Promise.resolve({});
  return Promise.resolve()
    .then(() => spaceInfoFn())
    .catch(() => ({}));
}
// The default bot (Eleven), for modules that speak in Eleven's voice or need to
// know whether conversational AI is on here (kind === "ai"). Null when no bot.
export function defaultBot() {
  return defaultBotFn ? defaultBotFn() : null;
}
// Open a personal app's own thread (created on first use) — for a chip that invites
// someone to try To-do / Reminders. Leaving the current context is always their tap.
export async function openAppThread(name) {
  if (!resolveAppThread || !openThreadFn) return;
  const id = await resolveAppThread(name);
  if (id) openThreadFn(id);
}
// The guided tour lives in your DM with Eleven. When "Show me around" is tapped
// from anywhere else, this navigates there (finding or creating the DM) and
// returns a notice sink bound to it, so the rest of the tour renders in the DM.
// Returns null when there's no Eleven to DM (the tour then just stays in place).
// shell.js injects the implementation (roster + DM create + open live there).
let elevenTourFn = null;
export function setElevenTour(fn) {
  elevenTourFn = fn;
}
export function elevenTour() {
  if (!elevenTourFn) return Promise.resolve(null);
  return Promise.resolve()
    .then(() => elevenTourFn())
    .catch(() => null);
}

// ---- conversational answers ----------------------------------------------
//
// A scripted conversation (the setup flow) can ask a question and take the next
// thing typed in that thread's composer as the answer. The message still sends
// normally — the answer is a real chat bubble in the transcript — the waiter is
// just told what it said. One waiter per thread; asking again replaces it.
const answerWaiters = new Map(); // threadId → fn(text, respond)

export function awaitAnswer(threadId, fn) {
  answerWaiters.set(threadId, fn);
}
// The label ("Your name:") is presentation for the waiter, but they live in
// different modules — chat.js registers this hook so EVERY cancelled ask
// clears its labelled composer too (#1375): the dismiss X, a chip's
// cancelInput, the folded re-derive. Before the hook, a cancelInput chip
// stranded the pill until the next send.
let answerCancelledHook = null;
export function setAnswerCancelledHook(fn) {
  answerCancelledHook = fn;
}
export function cancelAnswer(threadId) {
  answerWaiters.delete(threadId);
  if (answerCancelledHook) answerCancelledHook(threadId);
}
// Whether a script sits parked on a question here — the setup flow's folded
// hook uses it to tell "parked, needs a re-derive" from "mid-run or ended".
export function hasAnswerWaiter(threadId) {
  return answerWaiters.has(threadId);
}
// Called by the chat app after a message actually sent. Consumes the waiter —
// a follow-up question re-arms it — and returns whether one was listening.
// `payload` is the sent message ({ text, attachments }) so a script can also
// take a PHOTO as the answer (the setup flow's server-photo step); a bare
// string is accepted for convenience.
export function deliverAnswer(threadId, payload, respond) {
  const fn = answerWaiters.get(threadId);
  if (!fn) return false;
  answerWaiters.delete(threadId);
  const p = typeof payload === "string" ? { text: payload } : payload || {};
  fn(p.text || "", p, respond);
  return true;
}

// ---- setup bridge ----------------------------------------------------------
//
// The first-run setup conversation (apps/setup.js) is a HOST-LEVEL script like
// the tour — it writes real instance settings, which no mini-app may do (apps
// never fetch). shell.js injects these capabilities; the script only ever talks
// to this bridge. Null until a host provides it (e.g. Node tests, native embed).
let setupBridgeImpl = null;
export function setSetupBridge(b) {
  setupBridgeImpl = b;
}
export function setupBridge() {
  return setupBridgeImpl;
}

function makeCtx(threadId, app) {
  return {
    threadId,
    // Emit a typed event into the thread (encrypted + sent as a normal message).
    // The transport injects `name` (your screen name), `ts` (send time) and `uid`
    // (your user id) onto every event, so a handler can read e.name/e.ts/e.uid
    // without the emitter setting them.
    emit: (event) => (transport ? transport(threadId, event) : Promise.resolve(false)),
    // A stable unique id for app entities (todo items, etc). Mint one per new
    // entity in the emit; later events (done/remove) reuse that id.
    id: () => crypto.randomUUID(),
    // Namespace resolvers bound to THIS app: ctx.ev("add") → "todo.add",
    // ctx.cls("item") → "todo-item". The same strings the app's `events` map
    // declares (via the module-level namespace()) — one source of truth for the
    // prefix, so a render/command reference can never drift from the fold's keys.
    ev: app.ns.ev,
    cls: app.ns.cls,
    // The current user's id — for per-user logic (whose vote, etc).
    me: currentUser,
    // Your screen name — lets an app recognise your own legacy (uid-less)
    // messages by name, mirroring ownMessage()'s fallback in the original feed.
    meName: currentUserName,
    // Latest state: a derived read over the app's folded event log. No second
    // store — two devices folding the same events converge by construction.
    getState: () => appStateFor(threadId, app.name),
    // Schedule an event for future delivery BY THE SERVER: at `whenMs` (epoch
    // ms) the event arrives in this thread like any other — folded everywhere,
    // notified via the app's notify hook, pushed to closed apps (give the event
    // a `notice: {title, body}` for that). Returns a schedule id to cancel with,
    // or null. Store the id in an emitted event so ANY device can cancel it.
    schedule: (event, whenMs) =>
      schedTransport ? schedTransport.schedule(threadId, event, whenMs) : Promise.resolve(null),
    // Cancel a pending scheduled event by the id schedule() returned.
    unschedule: (sid) => (schedTransport && sid ? schedTransport.cancel(sid) : Promise.resolve(false)),
    // Emit a relay-only event: delivered live to the thread's members (including
    // your own echo), never stored or folded. For presence traffic — the
    // receiving app handles it in its `ephemeral(event, ctx)` hook.
    emitEphemeral: (event) =>
      ephemeralTransport ? ephemeralTransport(threadId, event) : Promise.resolve(false),
    // Start a ticker the framework stops for you when the surface is redrawn or
    // the thread is reset — no timer bookkeeping in the app (used by render only).
    interval: (fn, ms) => {
      if (typeof setInterval === "undefined") return null;
      const id = setInterval(fn, ms);
      addCleanup(threadId, app.name, () => clearInterval(id));
      return id;
    },
    // Register any teardown to run before the next render / on thread reset.
    onCleanup: (fn) => addCleanup(threadId, app.name, fn),
    // Where THIS ctx's copy lives — "you" (the app's own thread), "chat" (a
    // shared copy in a conversation), or "space" (the one space-wide
    // instance). Apps may word replies with it (todo names the destination
    // list); the framework stamps routed replies with the place regardless
    // (see runCommand), so the disclosure never depends on app cooperation.
    place: threadId === spaceThreadId() ? "space" : threadOwnerApp(threadId) === app ? "you" : "chat",
    // Show this app instance — for an action chip a command offers, so moving
    // out of the current context is always the user's tap. Routed per place
    // (see setInstanceOpener); the bare thread-open is only a degraded
    // fallback for hosts that never inject the opener.
    open: () => (instanceOpenFn ? instanceOpenFn(app.name, threadId) : openThreadFn ? openThreadFn(threadId) : undefined),
    // Privileged host capabilities (session keypair / roster / fetch), injected
    // by shell.js — narrow by design (see setHostBridge). null in the native embed.
    host: hostBridge,
  };
}

// ---- commands -----------------------------------------------------------

// Bot-floor commands the CLIENT now answers directly (not the bot), with a private
// "only visible to you" notice — so they work in EVERY thread, bot present or not.
// They still live in BOT_COMMANDS (the sidecar keeps its own handler + the "/"
// typeahead lists them), but runCommand catches them before sending, and
// commandCatalog flags them non-bot so the typeahead shows them everywhere.
const CLIENT_ANSWERED = new Set(["/help"]);

// Floor commands the CLIENT answers in place, owned by no app and never sent to a
// bot (like /help, but contributed by a feature module — e.g. /tutorial). Each is
// run(args, threadId, reply), rendering private notices via reply. Kept apart from
// BOT_COMMANDS so the sidecar never sees a command it has no handler for, and
// listed in the "/" typeahead everywhere (bot:false), like the client-answered set.
const floorCommands = new Map(); // name -> { desc, args, run(args, threadId, reply) }
export function registerFloorCommand(name, spec) {
  floorCommands.set(name, { desc: (spec && spec.desc) || "", args: (spec && spec.args) || "", run: spec && spec.run });
}

// helpNotice lists the commands you can use, as the private "/help" reply. Mirrors
// the typeahead: the bot's commands (/theme, …) show only where a bot can answer
// them, so /help never advertises a command that would do nothing here.
function helpNotice(threadId) {
  const hasBot = threadHasBotFn ? !!threadHasBotFn(threadId) : false;
  const lines = commandCatalog(threadId)
    // Alt rows (the "@me"/"@everyone" variants the typeahead offers) would
    // triple some verbs here — the closing sentence teaches the flags once.
    .filter((c) => (!c.bot || hasBot) && !c.alt)
    .map((c) => `${c.name}${c.args ? " " + c.args : ""} — ${c.desc}`);
  // The one routing sentence (the "places" grammar) — /help teaches the same
  // rule the typeahead labels disclose per keystroke, in the same words. The
  // space clause and @everyone only teach while some listed app can actually
  // live there: with shipped apps parked at you+chat (docs/space-apps.md
  // § The pullback), mentioning @everyone would teach a dead end.
  const spacey = listedApps().some((a) => a.places.includes("space"));
  const text = lines.length
    ? "Commands you can use:\n" +
      lines.join("\n") +
      `\n\nA command acts on the nearest copy of its app — this chat's${spacey ? ", then the space's" : ""}, then yours. Each line above names where it lands. Point one at a place yourself with ${ME_FLAG}${spacey ? `, ${HERE_FLAG}, or ${EVERYONE_FLAG}` : ` or ${HERE_FLAG}`} — e.g. /todo ${ME_FLAG} dentist.`
    : "No commands are available here yet.";
  return { sender: defaultBotFn ? defaultBotFn() : null, text };
}

// parseCommand pulls the command out of "/todo buy milk" → {name:"/todo",
// args:"buy milk", app, local}. `app` is the owning app, or null when the text
// is "/word" but no app owns it (a FAILED command — the caller answers with an
// "unknown command" reply rather than broadcasting it). Returns null only when
// the text isn't a command attempt at all: no leading "/", or a bare "/" / "/ …"
// (a lone slash is punctuation, sent as normal text). Pass the thread the text
// was typed in as `threadId` and the owning app's LOCAL commands resolve there
// first ("/add" in the To-do thread) — without it, only global commands match.
export function parseCommand(text, threadId) {
  if (!text || text[0] !== "/") return null;
  const m = /^\/(\S+)/.exec(text);
  if (!m) return null; // "/" alone or "/ …" → literal text, not a command
  const name = "/" + m[1];
  const args = text.slice(name.length).trim();
  const owner = threadId !== undefined ? threadOwnerApp(threadId) : null;
  if (owner && owner.commands[name] && owner.commands[name].local) {
    return { name, args, app: owner, local: true };
  }
  return { name, args, app: commandOwner.get(name) || null, local: false };
}

// defaultCommandFor: the command that plain (non-slash) text typed into
// `threadId` should run — { app, name, spec } — or null when the thread isn't
// an app-thread, the app declares no defaultCommand, or a bot member is present
// (an LLM answering the thread makes plain text a real message again, so the
// implicit routing steps aside). This is the whole "typing into To-do adds a
// to-do" decision, kept pure so web, tests, and native mirror one rule.
export function defaultCommandFor(threadId) {
  const app = threadOwnerApp(threadId);
  if (!app || !app.defaultCommand) return null;
  const spec = app.commands[app.defaultCommand];
  if (!spec || !spec.run) return null;
  if (threadHasBotFn && threadHasBotFn(threadId)) return null;
  return { app, name: app.defaultCommand, spec };
}

// ---- @-mentioning a group app --------------------------------------------
//
// In a chat that has apps added, "@To-do buy milk" runs the app's DEFAULT
// command with the rest of the text: the mention is the address, the text is
// the action, and what lands in the thread is the EVENT (folded by every
// member) — not a message. The same "the message becomes the action" idea as
// defaultCommand in a personal app-thread, made explicit because a group's
// plain text is real conversation that an app must never eat (see CLAUDE.md).

// mentionableApps: the apps "@App …" can address in a thread — the chat's own
// added apps first (the nearer scope), then the space-wide installs, deduped.
// A space-installed app is mentionable in EVERY chat; its default command acts
// on the shared space instance (see runAppMention's target resolution).
// Exported for the shell's "@" typeahead, so what's suggested and what
// resolves stay one list.
export function mentionableApps(threadId) {
  const out = [...groupAppsFor(threadId)];
  for (const a of spaceAppsFor()) {
    if (!out.some((g) => g.name === a.name)) out.push(a);
  }
  return out;
}

// parseAppMention pulls the addressed app out of leading-@ text —
// "@To-do buy milk" → { app, args: "buy milk" } — or null when the text doesn't
// address an added app. Matches an ADDED app (this thread's groupapps state, or
// a space-wide install) by title or name, case-insensitively, and requires the
// mention to break on whitespace so "@To-dos…" never matches To-do. Pure, so
// it's testable in Node.
export function parseAppMention(text, threadId) {
  if (!text || text[0] !== "@") return null;
  for (const app of mentionableApps(threadId)) {
    if (!app.defaultCommand) continue;
    for (const label of [app.title, app.name]) {
      if (!label) continue;
      if (text.slice(1, 1 + label.length).toLowerCase() !== label.toLowerCase()) continue;
      const rest = text.slice(1 + label.length);
      if (rest && !/^\s/.test(rest)) break; // mid-word — not this app's mention
      return { app, args: rest.trim() };
    }
  }
  return null;
}

// runAppMention executes "@App <text>" typed in `threadId`: the app's default
// command runs with ctx bound to THAT thread, so the event lands in the group
// log. Returns true when the text addressed an added app — the composer then
// clears instead of sending a message. Confirmation replies are suppressed
// (the folded event already shows as an action line — the signal is `short`,
// see noticeCalmsDown); content replies (a usage line for a bare "@To-do")
// still render privately where you typed, via respond.
export function runAppMention(text, threadId, respond) {
  const m = parseAppMention(text, threadId);
  if (!m) return false;
  const spec = m.app.commands[m.app.defaultCommand];
  if (!spec || !spec.run) return false;
  const label = m.app.title || m.app.name;
  const sender = { name: label, glyph: m.app.glyph, logo: m.app.logo, kind: "app" };
  const reply = (r) => {
    try {
      respond && respond({ sender, ...r });
    } catch (e) {
      console.error(e);
    }
  };
  // A bare mention of a command that expects arguments gets the usage line in
  // MENTION form — the command's own usage would name a slash verb (/add) that
  // doesn't resolve in this thread.
  if (!m.args && spec.args) {
    reply({ text: `Usage: @${label} ${spec.args}` });
    return true;
  }
  // The mention acts on the NEAREST copy, mirroring instanceThread's order
  // synchronously (runAppMention's boolean return gates the composer, so it
  // can't await): this chat's instance when added here, else the space-wide
  // one mentionableApps admitted. Panels and replies stay where you typed.
  const target = groupAppsFor(threadId).some((a) => a.name === m.app.name) ? threadId : spaceThreadId();
  if (!target) return false;
  const ctx = makeCtx(target, m.app);
  ctx.reply = (r) => {
    if (noticeCalmsDown(r)) return; // the action line in the feed is the record
    // A mention routed to the space instance labels its (content/error)
    // replies like a routed slash command does — same disclosure, same words.
    reply(target !== threadId ? { place: ctx.place, ...r } : r);
  };
  // Mentions get the same transient-panel doorway a slash command does — the
  // mention is typed in this thread, so the panel opens right here.
  ctx.panel = (s) => openCommandPanel(threadId, panelSpecFor(m.app, ctx, sender, s));
  ctx.closePanel = () => closeCommandPanel(threadId);
  Promise.resolve(spec.run(m.args, ctx)).catch((e) => console.error(e));
  return true;
}

// ---- place flags: the @-keywords that aim a command at a place -------------
//
// ONE spot for the spellings, so playing with the words is a one-line change
// (@everyone is a lot to type — @all? @space?): every surface that SHOWS a
// flag (the typeahead's alt rows, /help's closing sentence, refusal copy)
// reads the canonical constant, and the parsers accept it plus its aliases.
// If a canonical spelling ever changes, move the old one into the alias list
// so members' muscle memory keeps working.
export const HERE_FLAG = "@here";
export const ME_FLAG = "@me";
export const EVERYONE_FLAG = "@everyone";
// Accepted on parse, never shown — some people will guess the place's own name.
export const EVERYONE_ALIASES = ["@space"];
// Only a LEADING flag counts, and it must break on whitespace ("@heresy" is
// just text): matched flag → the rest of the args in group 1.
const flagRe = (...flags) => new RegExp("^(?:" + flags.join("|") + ")(?:\\s+([\\s\\S]*))?$");
const HERE_RE = flagRe(HERE_FLAG);
const EVERYONE_RE = flagRe(EVERYONE_FLAG, ...EVERYONE_ALIASES);
const ME_RE = flagRe(ME_FLAG);

// parseHere pulls the "@here" flag off a command's arguments — the general
// pattern "/todo @here buy milk": the flag addresses THIS chat's shared
// instance, installing the app first if it isn't added yet (see runCommand).
// Returns { rest } with the remaining args, or null when the flag isn't
// present. Pure, so it's testable in Node.
export function parseHere(args) {
  const m = HERE_RE.exec((args || "").trim());
  return m ? { rest: (m[1] || "").trim() } : null;
}

// parseEveryone is @here's space-wide sibling: "/stickers @everyone" installs
// the app for the WHOLE space (a bare flag is just the install; trailing text
// runs the command against the fresh space instance). Pure, so it's testable
// in Node.
export function parseEveryone(args) {
  const m = EVERYONE_RE.exec((args || "").trim());
  return m ? { rest: (m[1] || "").trim() } : null;
}

// parseMeFlag completes the family toward PRIVACY: "/todo @me dentist" files
// into YOUR copy even where a chat or space copy claims the bare verb — the
// escape hatch points at the safe place. (Named -Flag to keep clear of
// parseMeCommand, the "/me waves" emote.) Pure, so it's testable in Node.
export function parseMeFlag(args) {
  const m = ME_RE.exec((args || "").trim());
  return m ? { rest: (m[1] || "").trim() } : null;
}

// ---- command panels: a transient surface a command opens ------------------
//
// A command can answer with more than a private reply: it can open a PANEL — a
// temporary, interactive surface in the chat you TYPED in (just above the
// composer by default, or pinned above the feed with position: "top"). It's
// the richer sibling of the reply, still in place: /gif would show a grid of
// results, tapping one attaches it and dismisses the panel. A panel is
// client-only chrome — never sent, never folded, gone on dismissal or when the
// pane unmounts — so it carries no events and no durable state. One panel per
// thread: opening another replaces it. The USER dismisses it (its ✕, or
// Escape) or the APP does (panel.close()). The chat app injects the host that
// actually draws it; openCommandPanel returns false when the thread has no
// mounted chat surface, so a command can fall back to a plain reply.
let panelHost = null; // (threadId, spec|null) => boolean — the chat app injects it
export function setCommandPanelHost(fn) {
  panelHost = fn;
}
export function openCommandPanel(threadId, spec) {
  if (!panelHost || !spec || typeof spec.render !== "function") return false;
  return !!panelHost(threadId, spec);
}
export function closeCommandPanel(threadId) {
  if (panelHost) panelHost(threadId, null);
}
// A host-side observer of panel visibility, fired by the HOST's controller for
// every show and dismiss — command open, replacement, the ✕, Escape, and the
// app's own panel.close() all land here, so it's the one reliable signal that
// the panel's box appeared or went away. The command-host embed (the native
// Mac shell's panel webview) uses it to tell the shell to reveal or collapse
// the webview around the panel.
let panelObserver = null; // (threadId, spec|null) => void
export function setCommandPanelObserver(fn) {
  panelObserver = fn;
}
// Additive observers, for host chrome that mirrors panel state without owning
// it (the shell's Views button names whatever the sidebar is showing). The
// single set-slot above stays the command-host embed's — the two never fight.
const panelObservers = new Set();
export function addCommandPanelObserver(fn) {
  panelObservers.add(fn);
}
export function notifyCommandPanel(threadId, spec) {
  for (const fn of panelObserver ? [panelObserver, ...panelObservers] : [...panelObservers]) {
    try {
      fn(threadId, spec || null);
    } catch (e) {
      console.error(e);
    }
  }
}

// panelSpecFor resolves a command's panel request to the host spec. Two forms:
// a `render` closure (the trusted-world original), or the DECLARATIVE form —
// ctx.panel({ title, data }) plus a top-level `panel(data, el, panelCtx)` hook
// on the app. The declarative form is the one the member-app sandbox supports
// (a closure can't cross its bridge), and it works identically here, so one
// app file runs compiled-in or uploaded. panelCtx = the host handle (close /
// insertText / …) plus the app ctx's emit/id/me/getState.
function panelSpecFor(app, ctx, sender, spec) {
  const s = { sender, ...spec };
  if (typeof s.render !== "function" && app && typeof app.panel === "function") {
    const data = s.data === undefined ? null : s.data;
    s.render = (el, handle) =>
      app.panel(data, el, { ...handle, emit: ctx.emit, id: ctx.id, me: ctx.me, getState: ctx.getState });
  }
  return s;
}

// /me is unlike every other command: it BROADCASTS a real message (an
// action-style line, `{text, action:true}`) rather than answering privately,
// so the composer (chat.js) handles it directly, before runCommand ever sees
// the text. parseMeCommand pulls the action out of "/me waves" → "waves" (or
// "" for a bare "/me"), or null when the text isn't a /me line at all — kept
// pure + exported so it's unit-tested without a DOM.
export function parseMeCommand(text) {
  const m = /^\/me(?:\s+([\s\S]*))?$/i.exec((text || "").trim());
  return m ? (m[1] || "").trim() : null;
}

// runCommand executes a slash command, answering IN PLACE via respond(response)
// — a private "only visible to you" reply the caller renders in the CURRENT
// thread's feed (see buildLocalNotice). Returns true synchronously whenever the
// text was a command attempt (registered OR not), so the composer clears and a
// mistyped "/foo" is never broadcast to the thread. A personal app's command is
// routed to the user's own app-thread (created on first use) no matter which
// chat it was typed in; a shared app's command targets the current chat. The
// handler answers with ctx.reply(...); it never navigates — moving out of
// context is only ever an action chip the user taps (see CLAUDE.md).
export function runCommand(text, activeThreadId, respond) {
  const cmd = parseCommand(text, activeThreadId);
  if (!cmd) return false; // not a command attempt → let the composer send it
  const reply = (r) => {
    try {
      respond && respond(r);
    } catch (e) {
      console.error(e);
    }
  };
  if (!cmd.app) {
    // A registered floor command (e.g. /tutorial) answers itself, in place.
    const floor = floorCommands.get(cmd.name);
    if (floor && floor.run) {
      floor.run(cmd.args, activeThreadId, reply);
      return true;
    }
    // /help (and any other CLIENT_ANSWERED floor command) is answered right here
    // with a private notice — no bot needed, so it works in every thread.
    if (cmd.name === "/help") {
      reply(helpNotice(activeThreadId));
      return true;
    }
    // Any other bot command (/theme, …) is SENT so the bot answers it: return false
    // to let the composer post it. Only a truly unknown "/word" is caught + answered.
    if (BOT_COMMANDS[cmd.name]) return false;
    // In an app's own thread the app answers for itself; elsewhere Eleven does.
    const owner = threadOwnerApp(activeThreadId);
    const sender = owner ? { name: owner.title || owner.name, glyph: owner.glyph, logo: owner.logo, kind: "app" } : defaultBotFn ? defaultBotFn() : null;
    reply({ sender, text: `${cmd.name} isn't a command. Type / to see what's available.` });
    return true; // swallow — a failed command is answered, not broadcast
  }
  const app = cmd.app;
  (async () => {
    let target = activeThreadId;
    let args = cmd.args;
    const sender = { name: app.title || app.name, glyph: app.glyph, logo: app.logo, kind: "app" };
    // "/todo @here buy milk" — the @here flag addresses THIS chat's shared
    // instance, INSTALLING the app into the group first if needed (the same
    // groupapps.add the Add-apps sheet emits, so everyone gets the widget bar
    // and the action line). A bare "/todo @here" is just the install. Only
    // meaningful for a group-capable personal app in a group — anywhere else
    // it answers with a private explanation rather than mis-filing the text.
    // Any chat-placeable OR personal app parses the flag: for a chat-only
    // app (Poll) @here is redundant — its bare verb already adopts into the
    // group — but a redundant flag must be STRIPPED, never folded into the
    // user's content ("@here Pizza?" is not a poll title).
    const here = !cmd.local && (app.places.includes("you") || app.places.includes("chat")) && parseHere(args);
    // "/stickers @everyone …" — @here's space-wide sibling: install the app
    // for the WHOLE space (creating the space thread on first use), then run
    // any trailing text against the shared space instance. Works from any
    // chat — that's the point — and answers with a private explanation when
    // the app can't be space-installed or the keys aren't ready yet.
    const everyone = !cmd.local && !here && parseEveryone(args);
    // "/todo @me …" — the family's third member, pointing at PRIVACY: file
    // into your own copy even where a chat or space copy claims the bare
    // verb. No install side effects ever (the personal thread is created on
    // demand, which is already the bare verb's behaviour when nothing nearer
    // exists); a bare "@me" just gets the command's own usage reply.
    const meFlag = !cmd.local && !here && !everyone && parseMeFlag(args);
    if (meFlag) {
      args = meFlag.rest;
      if (!app.places.includes("you")) {
        reply({ sender, text: app.placeNote || `${app.title || app.name} doesn't keep a just-for-you copy.` });
        return;
      }
      target = resolveAppThread ? await resolveAppThread(app.name) : null;
      if (!target) return;
    } else if (here) {
      args = here.rest;
      if (!app.places.includes("chat")) {
        reply({ sender, text: `${app.title || app.name} can't be shared to a chat.` });
        return;
      }
      if (!(threadIsGroupFn && threadIsGroupFn(activeThreadId))) {
        reply({ sender, text: `${HERE_FLAG} shares an app with a group — it only works in a group chat.` });
        return;
      }
      if (!(await installGroupApp(activeThreadId, app))) {
        reply({ sender, text: `Couldn't add ${app.title || app.name} — check your connection and try again.` });
        return;
      }
      if (!args) return; // just the install — the "added … to this chat" action line is the record
      // target stays THIS chat: the event goes to the shared instance.
    } else if (everyone) {
      args = everyone.rest;
      if (!app.places.includes("space")) {
        reply({ sender, text: `${app.title || app.name} can't be installed for the whole space.` });
        return;
      }
      if (!spaceInstallPolicy().canInstall) {
        reply({ sender, text: `Only admins can add apps for everyone in this space.` });
        return;
      }
      if (!(await installSpaceApp(app))) {
        reply({ sender, text: `Couldn't install ${app.title || app.name} — check your connection and try again.` });
        return;
      }
      if (!args) {
        reply({
          sender,
          text: `${app.title || app.name} is added for everyone in this space — its commands now work in every chat.`,
          short: `added for everyone`,
          // Leaving the chat stays the user's tap (commands answer in place)
          // — but the new home is one chip away, like every "View <app>".
          ...(app.render
            ? { actions: [{ label: `View ${app.title || app.name}`, run: () => (instanceOpenFn ? instanceOpenFn(app.name, spaceThreadId()) : undefined) }] }
            : {}),
        });
        return;
      }
      target = spaceThreadId(); // the trailing text acts on the space instance
    } else {
      // A LOCAL command only exists in the thread it was typed in — it targets
      // that thread directly, no routing. A global personal command routes to
      // its own app-thread from anywhere — UNLESS a nearer shared instance
      // claims the verb: the app's OWN thread wins outright (the same verb
      // always addresses the instance you're looking at), then an app ADDED
      // to the chat you're typing in (groupAppsFor), so "/todo" there files
      // into the GROUP list, exactly like "@To-do"; failing those, an app
      // INSTALLED FOR THE SPACE (spaceAppsFor) wins from every chat — one
      // shared instance, which is what "installed for everyone" means. Your
      // personal list stays reachable from its own thread.
      target = await instanceThread(app, activeThreadId, { local: cmd.local });
      // A CHAT-PLACE-ONLY app (no personal copy — poll, whiteboard) acts in
      // the chat it was typed in, so using it IS adopting it: auto-add the
      // app to this group's registry when missing — the same groupapps.add
      // the sheet emits, so everyone gets the action line and the widget
      // bar. Groups only: registry adds are a group act (the sheet's rule),
      // and elsewhere the command still answers in place.
      if (
        !cmd.local &&
        !app.places.includes("you") &&
        app.places.includes("chat") &&
        target === activeThreadId &&
        threadIsGroupFn &&
        threadIsGroupFn(activeThreadId) &&
        !groupAppsFor(activeThreadId).some((a) => a.name === app.name)
      ) {
        await installGroupApp(activeThreadId, app);
      }
    }
    if (!target) {
      // No copy of this app is reachable, so there is nowhere for the command to
      // act: a personal app's thread couldn't be created, or — for an implicitly
      // space-placed app — the space thread isn't here (a native embed never
      // loads it; a member's instance key may still be syncing). This used to
      // return silently, which reads as a broken command; naming it is cheap and
      // true for every app.
      reply({ sender, text: `${cmd.name} isn't available here yet.` });
      return;
    }
    const ctx = makeCtx(target, app);
    // ctx.reply is the private "only visible to you" reply, rendered where you
    // TYPED. When you're already IN the app's thread, CONFIRMATIONS are skipped
    // — the event itself lands as a visible action line, so echoing it would be
    // redundant — but a reply with no `short` is content or an error ("when
    // should I remind you?"), the command's only feedback, so it always shows.
    // "Has a short" == "is a transient confirmation" (see noticeCalmsDown).
    ctx.reply = (r) => {
      if (target === activeThreadId && r && r.short) return;
      // A ROUTED reply says where it acted (the typeahead's vocabulary — see
      // placePhrase): the reply renders where you typed, but the data landed
      // in another place, and naming it is the whole disclosure. Stamped by
      // the framework so it never depends on the app's own wording — member-
      // built apps get it for free. (The app may still override `place`.)
      reply({ sender, ...(target !== activeThreadId ? { place: ctx.place } : {}), ...r });
    };
    // ctx.panel opens a transient results surface where you TYPED (like
    // ctx.reply, it's bound to the active thread, not the routed target) —
    // see the command-panels section above. Returns false when this thread
    // can't draw one, so the command can answer with a reply instead.
    ctx.panel = (spec) => openCommandPanel(activeThreadId, panelSpecFor(app, ctx, sender, spec));
    ctx.closePanel = () => closeCommandPanel(activeThreadId);
    await app.commands[cmd.name].run(args, ctx);
  })();
  return true;
}

// The registered commands as { name, desc, args, bot } — feeds the "/" typeahead
// and /help. Pass the thread being typed in as `threadId` and the list becomes
// contextual: inside an app's own thread its LOCAL commands lead (they're the
// verbs that act right here), and the app's global routing aliases (/todo in the
// To-do thread) are dropped as redundant. Other apps' global commands stay — they
// work from anywhere by design. The caller may hide `bot` ones in threads with no
// bot (see shell.js typeaheadItems).
export function commandCatalog(threadId) {
  const owner = threadId !== undefined ? threadOwnerApp(threadId) : null;
  const out = [];
  let ownerHasLocals = false;
  if (owner) {
    for (const [name, c] of Object.entries(owner.commands)) {
      if (!c.local) continue;
      ownerHasLocals = true;
      out.push({ name, desc: c.desc, args: c.args, bot: false });
    }
    // No locals → the app's global verbs ARE its in-thread verbs (Reminders'
    // /remind), so they lead here instead of dropping out.
    if (!ownerHasLocals) {
      for (const [name, c] of Object.entries(owner.commands)) {
        out.push({ name, desc: c.desc, args: c.args, bot: false });
      }
    }
  }
  for (const [name, app] of commandOwner.entries()) {
    // In its own thread the app already led with its verbs above: locals
    // supersede its global aliases (/todo duplicates /add), and lead-listed
    // globals must not repeat.
    if (owner && app === owner) continue;
    let desc = (app.commands[name] && app.commands[name].desc) || "";
    // Say WHERE the command's data will land — EVERY app command names its
    // place, mirroring runCommand's routing exactly (the "places" grammar,
    // docs/space-apps.md): this chat's shared copy, the space-wide copy, or
    // just for you, worded to read on from the desc as one sentence
    // (placeRowPhrase). Utility commands that keep no state anywhere (no
    // personal instance, not shared here or space-wide) stay unlabelled:
    // they act in place, so there is no place to name.
    const baseDesc = desc;
    let place = "";
    const addedHere = threadId !== undefined && groupAppsFor(threadId).some((a) => a.name === app.name);
    const inSpace = app.places.includes("space") && spaceAppsFor().some((a) => a.name === app.name);
    const inGroup = threadId !== undefined && threadIsGroupFn && threadIsGroupFn(threadId);
    if (addedHere) place = "chat";
    else if (inSpace) place = "space";
    else if (app.places.includes("you")) place = "you";
    if (desc && place) desc += " " + placeRowPhrase(place);
    const cmdArgs = (app.commands[name] && app.commands[name].args) || "";
    out.push({
      name,
      desc,
      args: cmdArgs,
      bot: false,
      // Where the command's data lands ("chat" | "space" | "you" | "") — the
      // typeahead ranks nearer places first (the places grammar).
      place,
    });
    // Offer the same verb with a place flag as extra rows — the typeahead is
    // where the flags are taught: nobody reads docs, everybody reads the menu.
    // Two flavours, told apart by their phrase: a copy that already exists
    // gets an ADDRESSING row (placeRowPhrase — where the text will land); a
    // place the flag would INSTALL INTO says so (installRowPhrase — "to a new
    // To-do app for this group"), so an install side effect is never hidden
    // behind the routing wording. Alt rows carry sortPlace = the bare verb's
    // place, so the typeahead's nearness sort keeps each alternate right
    // behind its default instead of ranking an install offer above it.
    const alt = (flag, phrase, altPlace) =>
      out.push({ name: `${name} ${flag}`, desc: baseDesc ? baseDesc + " " + phrase : "", args: cmdArgs, bot: false, place: altPlace, sortPlace: place, alt: true });
    if (place === "chat" || place === "space") {
      if (place === "chat" && inSpace) alt(EVERYONE_FLAG, placeRowPhrase("space"), "space");
      if (app.places.includes("you")) alt(ME_FLAG, placeRowPhrase("you"), "you");
    } else if (place === "you") {
      // The fresh case — nothing installed anywhere, the bare verb files
      // personally. The flags are how you PUT the app somewhere, so the rows
      // double as the install hint the old "— @here to share" suffix carried,
      // now covering the whole family and selectable like any other row.
      if (inGroup && app.places.includes("chat")) alt(HERE_FLAG, installRowPhrase(app.title || app.name, "chat"), "chat");
      if (app.places.includes("space") && app.listed && spaceInstallPolicy().canInstall) alt(EVERYONE_FLAG, installRowPhrase(app.title || app.name, "space"), "space");
    }
  }
  // Floor commands (e.g. /tutorial) are client-answered → shown in every thread.
  for (const [name, c] of floorCommands) out.push({ name, desc: c.desc, args: c.args, bot: false });
  // /me is handled by the composer itself (see parseMeCommand) — listed here only
  // so the "/" typeahead and /help surface it, like the client-answered set.
  out.push({ name: "/me", desc: "post an action line, e.g. /me waves", args: "<action>", bot: false });
  // bot:false for the ones the client answers itself (/help) → the typeahead lists
  // them in every thread, not only where a bot is present.
  for (const [name, desc] of Object.entries(BOT_COMMANDS)) out.push({ name, desc, args: "", bot: !CLIENT_ANSWERED.has(name) });
  return out;
}

// The registered command names (e.g. ["/todo"]).
export function commandNames() {
  return [...commandOwner.keys()];
}

// commandTakenBy: who owns a slash command right now — a registered app's
// name, "host" for the floor/bot/composer set (/help, /me, /theme, …), or ""
// when the name is free. The member-app gates (sandbox.js) refuse taken
// names, mirroring the event-type collision check: without this a member
// app could register /todo AFTER the built-in (member apps load later) and
// silently shadow it in commandOwner — routing every member's typed
// arguments into a log the hijacker can read.
export function commandTakenBy(name) {
  const owner = commandOwner.get(name);
  if (owner) return owner.name || "an app";
  if (BOT_COMMANDS[name] || floorCommands.has(name) || name === "/me" || name === "/help") return "host";
  return "";
}

// placePhrase: the STAND-ALONE vocabulary for naming a place — the routed
// reply's place footer and any surface that shows a place by itself (the
// places grammar, docs/space-apps.md). The "/" typeahead rows word places
// with the FLOWING forms below instead, because these don't concatenate
// after a command's desc. Pure, exported for tests.
export function placePhrase(place) {
  if (place === "you") return "just for you";
  if (place === "chat") return "shared in this chat";
  if (place === "space") return "for everyone in this space";
  return "";
}

// placeRowPhrase: how a "/" typeahead row words a place — flowing on from the
// command's own desc, so the whole row reads as one sentence: "Add a to-do
// just for you", "Add a to-do for this group". (placePhrase's stand-alone
// "shared in this chat" would misread here — it sounds like the TO-DO is
// shared.) Pure, exported for tests.
export function placeRowPhrase(place) {
  if (place === "you") return "just for you";
  if (place === "chat") return "for this group";
  if (place === "space") return "for this space";
  return "";
}

// installRowPhrase: the fresh-case sibling — the row's flag would CREATE the
// app's shared copy and file the command's action into it, and the row says
// exactly that ("Add a to-do to a new To-do app for this group"), so picking
// an install is never mistaken for mere routing. Pure, exported for tests.
export function installRowPhrase(title, place) {
  if (place !== "chat" && place !== "space") return "";
  return `to a new ${title} app ${placeRowPhrase(place)}`;
}

// spaceRowTitle: what the sidebar calls a space copy — "<Space name> To-do" —
// so it never reads as a twin of the personal "To-do" beside it (two
// same-named rows confused even with the badge). The space name only brands
// the row when it's real and short enough to leave the app title visible;
// unset (callers pass "" for the compiled-in default) or long names fall back
// to the plain word: "Space To-do". Pure, exported for tests.
export function spaceRowTitle(appTitle, spaceName) {
  const n = (spaceName || "").trim();
  return `${n && n.length <= 20 ? n : "Space"} ${appTitle}`;
}

// A CONFIRMATION reply is loud for a while, then calms down: after this long, the
// full card collapses to a one-line record. Exported + with pure sibling helpers
// so the decision is testable without a DOM.
export const NOTICE_COMPACT_AFTER_MS = 30000;

// Only a confirmation calms down — a genuine content reply (like /help) is a real
// chat message and stays put. The signal is already in the reply: a confirmation
// gives a terse `short` (what it shrinks to, e.g. `added "milk"`); /help gives
// none. So "has a short" == "is a transient confirmation that counts down."
export function noticeCalmsDown(spec = {}) {
  return !!(spec && spec.short && String(spec.short).trim());
}

// The two pieces the calmed-down one-liner shows: who answered, and a terse "what
// happened" — the reply's own `short` if it gave one (e.g. `added "milk"`), else
// its full text. Pure so it's unit-tested directly.
export function noticeParts({ sender, text, short } = {}) {
  return { from: (sender && sender.name) || "", what: (short || text || "").trim() };
}

// Whether a notice created at `at` (epoch ms) should already render compact by
// `now` — true once it's aged past the threshold. A reply reopened long after it
// landed (its node rebuilt on thread reopen) thus starts compact, no timer.
export function noticeIsCompact(at, now) {
  return !!at && now - at >= NOTICE_COMPACT_AFTER_MS;
}

function runNoticeAction(a) {
  try {
    a && a.run && a.run();
  } catch (e) {
    console.error(e);
  }
}

// Whether animations are allowed (honours the OS "reduce motion" setting).
// Exported for surface hosts (the chat app's command panel eases open/shut).
export function motionOK() {
  try {
    return !(typeof matchMedia !== "undefined" && matchMedia("(prefers-reduced-motion: reduce)").matches);
  } catch {
    return true;
  }
}

// The loud card, styled like a chat reply: the sender (+ AI/BOT badge) and the
// "Only visible to you" tag sit OUTSIDE the bubble (above it, like a message's
// name row), the reply text is a chat-style bubble, and any trusted action chips
// ({ label, run } — minted locally, so they bypass the untrusted-payload
// whitelist) sit below.
//
// Notice bodies render the same allowlisted CommonMark subset as chat messages
// (markdown.js, #531), so a command example in `backticks` shows as monospace
// code (and **bold**, links, lists etc. work too). renderTree builds DOM from
// text nodes + wrapper elements — never innerHTML, so untrusted text (a to-do
// name in a confirmation) stays inert. No mention hook here: notices are
// machine-authored, not member prose.
function renderNoticeBody(text, el) {
  renderTree(el, parseMessage(text));
}

function fillFullNotice(row, spec = {}, opts = {}) {
  const { sender, text, actions } = spec;
  // A continuation row in a same-speaker run drops the name/badge (they live on
  // the run's first bubble, like regular message runs) — but NEVER the privacy
  // tag: outside a solo thread, every full private notice stays labelled, or a
  // continuation would read as a public message.
  const head = document.createElement("div");
  head.className = "local-notice-head";
  if (!opts.cont && sender && sender.name) {
    if (sender.logo || sender.glyph) {
      const g = document.createElement("span");
      g.className = "local-notice-glyph";
      appGlyphInto(g, sender);
      head.appendChild(g);
    }
    const nm = document.createElement("span");
    nm.className = "local-notice-from";
    nm.textContent = sender.name;
    head.appendChild(nm);
    if (sender.kind === "ai" || sender.kind === "bot") {
      const badge = document.createElement("span");
      badge.className = "local-notice-badge";
      badge.textContent = sender.kind === "ai" ? "AI" : "BOT";
      head.appendChild(badge);
    }
  }
  // In a solo thread privacy is implicit — everything here is only yours.
  if (!opts.solo) {
    const tag = document.createElement("span");
    tag.className = "local-notice-tag";
    tag.textContent = "Only visible to you";
    head.appendChild(tag);
  }
  if (head.childElementCount) row.appendChild(head);

  // A chips-only notice (a persisted bubble's live actions) has no bubble of
  // its own — the text it belongs to is already in the feed as real history.
  if (text || spec.img || spec.quote) {
    const bubble = document.createElement("div");
    bubble.className = "local-notice-bubble";
    const body = document.createElement("div");
    body.className = "local-notice-body";
    renderNoticeBody(text || "", body);
    bubble.appendChild(body);
    // Quoted machine output (a provider's error line): set off visually as a
    // quotation under the prose — never dumped into the body where it reads as
    // the notice's own words. Plain textContent: it's evidence, not content.
    if (spec.quote) {
      const q = document.createElement("div");
      q.className = "local-notice-quote";
      q.textContent = String(spec.quote).slice(0, 600);
      bubble.appendChild(q);
    }
    // The place footer: a routed command's reply names where the data landed
    // (stamped by runCommand — see ctx.reply there). The reply renders where
    // you TYPED; this line says the action happened somewhere else.
    if (spec.place && placePhrase(spec.place)) {
      const pl = document.createElement("div");
      pl.className = "local-notice-place";
      pl.textContent = placePhrase(spec.place);
      bubble.appendChild(pl);
    }
    // An optional preview image (spec.img). Only ever an IN-CODE same-origin URL
    // (e.g. the setup conversation previewing /api/server-avatar) — never user text.
    if (spec.img) {
      const img = document.createElement("img");
      img.className = "local-notice-img" + (spec.imgRound ? " local-notice-img--round" : "");
      img.src = spec.img;
      img.alt = spec.imgAlt || "";
      // The image arrives after the notice was pinned and grows the feed —
      // re-pin, or everything after it (the next typing row!) hides below the fold.
      img.onload = () => {
        const feed = img.closest(".chatapp-feed");
        if (feed && feed.scrollHeight - feed.scrollTop - feed.clientHeight < 260) feed.scrollTop = feed.scrollHeight;
      };
      bubble.appendChild(img);
    }
    row.appendChild(bubble);
  }

  if (Array.isArray(actions) && actions.length) {
    if (!text && !spec.img) row.classList.add("local-notice--chips"); // hugs the bubble it belongs to
    const chipRow = document.createElement("div");
    chipRow.className = "chip-row";
    const paint = (btn, act) => {
      // A chip whose moment has passed (its step was answered or skipped —
      // a.stale() is the script's step guard) renders spent: disabled, and the
      // one that was actually tapped shows its past-tense label ("Skipped").
      const stale = !!(act.stale && act.stale());
      btn.className =
        "action-chip" +
        (stale ? " action-chip--spent" : "") +
        // The FIRST trailing chip carries the auto margin that pushes the
        // trailing run to the row's end; the rest just follow it.
        (act.trailingFirst ? " action-chip--trailing" : "");
      btn.textContent = stale && act.tapped ? act.done || act.label : act.label;
      btn.disabled = stale;
    };
    const buttons = [];
    let trailingSeen = false;
    for (const a of actions) {
      if (!a || !a.label) continue;
      if (a.trailing && !trailingSeen) {
        trailingSeen = true;
        a.trailingFirst = true;
      }
      const b = document.createElement("button");
      b.type = "button";
      paint(b, a);
      b.onclick = () => {
        if (a.stale && a.stale()) return; // raced a resolution — don't claim the tap did anything
        a.tapped = true;
        runNoticeAction(a);
        // An advancing tap resolves the step SYNCHRONOUSLY (go.taken flips in
        // run) — reflect it now, not at the next feed render.
        for (const [btn, act] of buttons) paint(btn, act);
      };
      buttons.push([b, a]);
      chipRow.appendChild(b);
    }
    row.appendChild(chipRow);
  }
}

// The calmed-down one-liner: glyph · sender · what happened · action link(s).
function fillCompactNotice(row, spec = {}) {
  row.classList.add("local-notice--compact");
  const { sender, actions } = spec;
  const { from, what } = noticeParts(spec);
  if (sender && (sender.logo || sender.glyph)) {
    const g = document.createElement("span");
    g.className = "local-notice-glyph";
    appGlyphInto(g, sender);
    row.appendChild(g);
  }
  if (from) {
    const nm = document.createElement("span");
    nm.className = "lc-from";
    nm.textContent = from;
    row.appendChild(nm);
  }
  if (what) {
    const summary = document.createElement("span");
    summary.className = "lc-summary";
    summary.textContent = what;
    row.appendChild(summary);
  }
  // The calmed one-liner keeps the place too — it's the durable record of the
  // interaction, and where it acted is part of what happened.
  if (spec.place && placePhrase(spec.place)) {
    const pl = document.createElement("span");
    pl.className = "lc-place";
    pl.textContent = placePhrase(spec.place);
    row.appendChild(pl);
  }
  if (Array.isArray(actions)) {
    for (const a of actions) {
      if (!a || !a.label) continue;
      if (a.stale && a.stale()) continue; // spent chips add nothing to a compact one-liner
      const b = document.createElement("button");
      b.type = "button";
      b.className = "lc-action";
      b.textContent = a.label;
      b.onclick = () => runNoticeAction(a);
      row.appendChild(b);
    }
  }
}

// Collapse the loud card down to the compact one-liner with a "blind up": swap in
// the compact content, then animate the row's HEIGHT from its full height down to
// the compact height so the feed below slides up smoothly instead of jerking.
// Reduced-motion (or a detached node — navigated away, the rebuilt node starts
// compact) just swaps instantly.
function collapseNotice(row, spec) {
  if (!row.isConnected) return;
  row.setAttribute("aria-live", "off"); // don't re-announce the collapsed copy
  const swap = () => {
    row.replaceChildren();
    fillCompactNotice(row, spec);
  };
  if (!motionOK()) {
    swap();
    return;
  }
  const startH = row.offsetHeight; // full height, before the swap
  swap();
  const endH = row.offsetHeight; // compact height, after the swap
  if (endH >= startH) return; // nothing to roll up
  row.style.overflow = "hidden";
  row.style.height = startH + "px";
  void row.offsetHeight; // force a reflow so the start height sticks
  row.style.transition = "height 0.28s ease";
  row.style.height = endH + "px";
  const cleanup = () => {
    row.style.removeProperty("height");
    row.style.removeProperty("overflow");
    row.style.removeProperty("transition");
  };
  // transitionend normally clears the inline styles; a timeout is the backstop
  // if it doesn't fire (e.g. the tab was hidden for the whole animation).
  row.addEventListener("transitionend", cleanup, { once: true });
  setTimeout(cleanup, 400);
}

// buildLocalNotice renders a command's private "only visible to you" reply as a
// CLIENT-ONLY feed row — never sent to the server or other members, gone on
// reload (like Slack's ephemeral replies). It PERSISTS: no auto-dismiss, so it
// stacks in the feed like a chat bubble and multiple replies pile up in order.
// It's loud at first, then calms: a fresh reply shows the full card and, after
// NOTICE_COMPACT_AFTER_MS, blind-collapses to a compact one-line record; a reply
// already older than that (rebuilt when you reopen the thread) starts compact.
// The chat app appends the returned node into its feed (chat.js keys it as a row).
export function buildLocalNotice(spec = {}, opts = {}) {
  const row = document.createElement("div");
  row.className = "local-notice";
  // Notices behave like regular participants: a run of them from the same
  // speaker keeps one header (opts.cont drops it), and in a solo thread the
  // "Only visible to you" tag is implicit (opts.solo drops it).
  if (opts.cont) row.classList.add("local-notice--cont");
  row.setAttribute("role", "status"); // announced to screen readers on insert
  row.setAttribute("aria-live", "polite");
  const at = spec.at || 0;
  const now = Date.now();
  // A fresh notice eases up into the feed like a live message; rebuilds of
  // older ones (thread reopened, feed refresh) don't re-animate.
  if (at && now - at < 3000) row.classList.add("appear");
  // Only confirmations calm down; a content reply (/help) renders full and stays.
  const calms = noticeCalmsDown(spec);
  if (calms && noticeIsCompact(at, now)) {
    fillCompactNotice(row, spec);
  } else {
    fillFullNotice(row, spec, opts);
    // A confirmation still inside its loud window schedules its collapse for the
    // time remaining before it's due to calm down.
    const remaining = calms && at ? Math.max(0, NOTICE_COMPACT_AFTER_MS - (now - at)) : 0;
    if (remaining > 0 && typeof setTimeout !== "undefined") {
      setTimeout(() => collapseNotice(row, spec), remaining);
    }
  }
  return row;
}

// ---- message actions ----------------------------------------------------

// An app can contribute an action to the chat message menu (long-press on touch,
// hover/press-hold on desktop) via a `messageAction(msg)` hook. Given a decrypted
// message ({ text, from }), it returns { label, glyph, run(ctx) } to offer the
// action, or null to sit this message out. Like a slash command, the action is
// routed into the app's own personal app-thread — created on first use — so, e.g.,
// saving a link someone posted files it into YOUR bookmarks, encrypted, without
// the server ever learning what (or that anything) was saved.
//
// messageActionsFor returns the applicable actions across all apps, each already
// bound to resolve + emit into the right app-thread and toast on success. shell.js
// appends these to both message menus.
export function messageActionsFor(msg) {
  const out = [];
  for (const app of apps) {
    if (!app.messageAction) continue;
    let spec = null;
    try {
      spec = app.messageAction(msg);
    } catch {}
    if (!spec || !spec.run) continue;
    out.push({
      label: spec.label,
      glyph: spec.glyph,
      run: async () => {
        // Always the PERSONAL instance — even when the app is added to this
        // group or installed for the space. Saving somebody's message
        // privately is the point of the gesture (see bookmarks.js); the
        // shared instances are reached by command/mention, always explicit.
        const target = resolveAppThread ? await resolveAppThread(app.name) : null;
        if (!target) return;
        await spec.run(makeCtx(target, app));
        if (toastFn) toastFn(`Added to ${app.title || app.name}`);
      },
    });
  }
  return out;
}

// ---- sidebar presence: previews + unread dots -----------------------------

// An app decides how its events appear in the chat list: `preview(event)`
// returns the sidebar preview line (or null to leave the existing preview),
// and `unread(event)` says whether a live event should light the thread's
// unread dot. Defaults preserve the old behaviour — app events are silent in
// the sidebar — so an app opts IN to presence (e.g. poll shows "📊 <question>"
// and marks unread when someone starts a poll). This removes the host's
// hardcoded "app events never preview/unread" special case: the app decides.
export function appPreview(event, opts) {
  const app = typeOwner.get(event && event.type);
  if (!app) return null;
  const you = !!(opts && opts.you);
  if (app.preview) {
    try {
      return app.preview(event, { you }) || null;
    } catch {
      return null;
    }
  }
  // The voice defaulting chain (docs/native-apps.md): no preview hook → the
  // chat projection speaks for the sidebar too, actor-prefixed the way the
  // feed prefixes action lines. Silent projections stay silent.
  try {
    let line = null;
    if (typeof app.groupFeedMessage === "function") line = app.groupFeedMessage(event);
    else if (typeof app.chatMessage === "function") line = app.chatMessage(event, { group: true });
    if (!line) return null;
    if (typeof line === "string") return line;
    if (typeof line.text !== "string" || !line.text) return null;
    if (!line.action) return line.text;
    return `${you ? "You" : event.name || "Someone"} ${line.text}`;
  } catch {
    return null;
  }
}

export function appUnread(event) {
  const app = typeOwner.get(event && event.type);
  if (!app || !app.unread) return false;
  try {
    return !!app.unread(event);
  } catch {
    return false;
  }
}

// ---- spontaneous app → user communication --------------------------------

// eventNotifies answers the one question the SENDER must settle before an event
// goes on the wire: does this deserve to buzz a phone? It rides out as the
// frame's plaintext `notify` flag (hub.go wsIn.Notify), so the server can skip
// the Web Push / APNs fan-out entirely for the events that don't — the only way
// a whiteboard stroke is truly silent on iOS, where an arrived push must always
// leave *something* behind (the extension has no filtering entitlement).
//
// The default is SILENCE. An app event notifies only when:
//   - it carries `notice: { title, … }` — the one field that alerts everywhere
//     (see notifyLive), so an app that already speaks needs no extra
//     declaration; or
//   - its type is in the app's `notifies` declaration — for events whose
//     wording comes from a projection or a `notify(event, ctx)` hook instead.
// Anything that isn't a registered app event (a plain chat message, a reaction)
// is not ours to silence: it notifies, exactly as before.
export function eventNotifies(event) {
  if (!event || !event.type) return true; // a plain chat message
  const app = typeOwner.get(event.type);
  if (!app) return true; // not a mini-app event (chat's own types are host-side)
  if (event.notice && event.notice.title) return true;
  const n = app.notifies;
  if (typeof n === "function") {
    try {
      return !!n(event);
    } catch {
      return false; // a broken declaration stays quiet rather than spamming
    }
  }
  return Array.isArray(n) && n.includes(event.type);
}

// notifyLive gives an app a voice when one of its events arrives LIVE (over the
// WebSocket — including a scheduled event the server just delivered), no matter
// which thread the user is looking at. Two ways to speak:
//   - the event carries a `notice: { title, body }` (encrypted like the rest of
//     the payload) — the ONE field that alerts everywhere: the service worker
//     shows it when the app is closed, this shows it when the app is open;
//   - or the app defines a `notify(event, ctx)` hook returning { title, body }
//     (or null for silence) — for wording that depends on current state.
// An app event that arrives while the page is HIDDEN raises a system
// notification (permission permitting) — the background equivalent of the push
// a closed app gets. There is deliberately no in-app floating toast: a live app
// event announces itself where it belongs — the event lands in its thread, which
// floats to the top of the chat list (sorted by recency) with an unread dot and
// preview. A pop-up that overlays whatever you're reading is exactly the thing
// CLAUDE.md bans. Never called during history refolds: replaying the past must not re-alert.
export function notifyLive(threadId, event) {
  const app = typeOwner.get(event && event.type);
  if (!app) return;
  let spec = null;
  if (app.notify) {
    try {
      spec = app.notify(event, makeCtx(threadId, app));
    } catch {}
  } else if (event.notice && event.notice.title) {
    spec = event.notice;
  }
  if (!spec || !spec.title) return;
  try {
    if (
      typeof Notification !== "undefined" &&
      Notification.permission === "granted" &&
      typeof document !== "undefined" &&
      document.visibilityState !== "visible"
    ) {
      new Notification(spec.title, { body: spec.body || "", tag: "lchat-app-" + app.name });
    }
  } catch {}
}

// ---- surfaces -----------------------------------------------------------

// renderInline asks the owning app for a stream line (a DOM node) representing an
// event, or null if the event should be silent in the feed. Used by appendMessage
// to give app events an optional presence in the message stream.
export function renderInline(app, event, meta) {
  if (!app || !app.renderEvent) return null;
  return app.renderEvent(event, meta || {});
}

// The legacy ambient-panel renderer (scope:"shared") is RETIRED — #405 closed:
// Poll and Whiteboard are chat-place apps in the widget bar now, and no app
// renders into a panel above the feed. A legacy custom app still declaring
// scope:"shared" degrades to command-only (its commands run; nothing mounts).

// renderApp draws a single (personal) app full-pane into `el` — the whole thread
// view when you open the app from the sidebar. State is the folded event log.
export function renderApp(threadId, appName, el) {
  const app = appByName(appName);
  if (!app || !app.render || !el) return;
  runCleanups(threadId, app.name);
  // A member-app mount tags the pane .sandbox-pane (sandbox.js), which now
  // strips the pane's padding; the tag must not survive onto a built-in app
  // reusing the same pane. The sandbox render re-adds it every time.
  if (!app.memberApp) el.classList.remove("sandbox-pane");
  if (!app.incremental) el.textContent = "";
  // A mini-app's render must NEVER take down the host. This surface can be the
  // whole thread, and it's reached on boot (reopening your last thread) — an
  // unguarded throw here white-screens the entire client ("Something went
  // wrong"). Contain it: log, and show a localized, non-fatal message in the
  // app's own pane so the rest of the app still loads.
  try {
    app.render(appStateFor(threadId, app.name), el, makeCtx(threadId, app));
  } catch (e) {
    console.error(`app "${app.name}" render failed:`, e);
    el.textContent = "";
    const p = document.createElement("p");
    p.style.cssText = "padding:16px;color:var(--muted);font-size:13px;line-height:1.5";
    p.textContent = `This view hit an error and couldn't load (${(e && e.message) || e}). Try reopening it.`;
    el.appendChild(p);
  }
}
