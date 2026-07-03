# Building a mini-app

A **mini-app** is a small client-side program that lives alongside chats — a
to-do list, a poll, reminders. This guide is written for both humans and LLMs:
follow it top to bottom and you can add a new app in one self-contained file.

## The one idea

An app has no server. It trades **typed events** over the same end-to-end
encrypted thread stream that chat messages use, and derives its state by
**folding** those events. The server only ever sees ciphertext, so it can't run
or even recognise app logic — everything happens in the browser.

> **The encrypted thread log IS the app's database.** You never store state; you
> emit events and fold them back into state. Two devices that fold the same
> events arrive at the same state by construction.

An app is four small things:

1. an **events map** — the event types it owns and how each folds into state,
2. an **initialState** — the empty state to start from,
3. **commands** and/or a **message action** — how a user creates events,
4. a **surface** — how state renders (a full pane, or a panel above a chat).

Everything ships in **one file** under `web/static/apps/`, including the app's
CSS. No build step; these are plain ES modules.

## A complete app

This is a real, working app — copy it, rename it, and change the guts. It's a
personal "Notes" list: `/note <text>` from any chat files a note; the app's own
sidebar pane lists them.

```js
// web/static/apps/note.js
import { defineApp, addItem, removeItem } from "../apps.js";

export const app = defineApp({
  name: "note",          // unique id, lowercase — also the event-type prefix
  title: "Notes",        // shown in the sidebar and header
  glyph: "📝",           // avatar glyph
  scope: "personal",     // its own sidebar thread, rendered full-pane

  // The empty state. A factory (not a value) so every thread gets its own.
  initialState: () => ({ items: [] }),

  // The events map: KEYS are the event types this app owns, VALUES fold each
  // event into new state. This one declaration is the whole model — the owned
  // types and the reducer are both derived from it. Handlers must be PURE:
  // return new state, never mutate the old. The collection helpers make that
  // easy and keep adds idempotent (see "Invariants" below).
  events: {
    "note.add": (s, e) => (e.text ? { items: addItem(s.items, { id: e.id, text: e.text, by: e.name || "" }) } : s),
    "note.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  // A slash command a user can type in any chat. It emits an event; because
  // this is a personal app, the event is routed into the user's own Notes
  // thread wherever they typed it, and they get a toast confirming it landed.
  commands: {
    "/note": (args, ctx) => {
      const text = args.trim();
      if (text) ctx.emit({ type: "note.add", id: ctx.id(), text });
    },
  },

  // The app's CSS travels with it — injected once by the framework. Read the
  // theme's CSS variables (var(--ink), var(--accent), …) so it follows the theme.
  styles: `
.note-item { display: flex; gap: 8px; padding: 6px 2px; border-bottom: 1px solid var(--border); }
.note-text { flex: 1 1 auto; overflow-wrap: anywhere; }
`,

  // Personal scope: `el` is the whole thread pane. Build DOM nodes and set
  // text with textContent — NEVER innerHTML for anything a user typed.
  render(state, el, ctx) {
    for (const item of state.items) {
      const row = document.createElement("div");
      row.className = "note-item";
      const text = document.createElement("span");
      text.className = "note-text";
      text.textContent = item.text; // user content → textContent, never innerHTML
      const rm = document.createElement("button");
      rm.textContent = "×";
      rm.onclick = () => ctx.emit({ type: "note.remove", id: item.id });
      row.append(text, rm);
      el.appendChild(row);
    }
  },
});
```

Then register it (one line) in `web/static/chat.js`, next to the others:

```js
import "/static/apps/note.js";
```

That's a whole app. Everything below is reference detail and the optional hooks.

## `defineApp(spec)` — the fields

| field          | required | what it is |
| -------------- | -------- | ---------- |
| `name`         | ✓ | Unique lowercase id. Also the conventional prefix for your event types. |
| `title`        | ✓ | Human name (sidebar, header). |
| `glyph`        | ✓ | One emoji/character used as the app's avatar. |
| `scope`        | ✓ | `"personal"` or `"shared"` — see below. |
| `initialState` | ✓ | `() => state`. A **factory**, called to seed each thread's empty state. |
| `events`       | ✓ | `{ "<type>": (state, event, meta) => state }`. The fold. |
| `commands`     |   | `{ "/cmd": (args, ctx) => void }`. Slash commands. |
| `render`       |   | `(state, el, ctx) => void`. Draws the surface. |
| `messageAction`|   | `(msg) => spec \| null`. Adds an item to the chat message menu. |
| `renderEvent`  |   | `(event, meta) => Node \| null`. An inline line in the message feed. |
| `styles`       |   | A CSS string, injected once. |

`defineApp` returns the app object (with `.types` and `.reduce` derived from
`events` — handy in tests).

### `scope`: personal vs shared

- **`personal`** — the app is *yours*. It gets its own single-member thread in
  the sidebar and renders **full-pane** (`el` is the whole thread view). A
  command or message action typed in *any* chat routes into your app-thread, no
  matter where you triggered it. Use for private tools: to-do, reminders,
  bookmarks. (Examples: `todo.js`, `remind.js`, `bookmarks.js`.)
- **`shared`** — the app runs **in the current chat**, visible to everyone in it,
  and renders as a **panel above the feed**. A command targets the current chat.
  Use for group tools: polls. (Example: `poll.js`.)

## The events map & the reducer

Each handler is `(state, event, meta) => newState`. Rules:

- **Pure & immutable.** Return new state; never mutate `state`. (Two devices fold
  the same events and must converge; the UI also re-folds on every reopen.)
- **You don't write a `default` case.** The framework returns state unchanged for
  any type your app doesn't handle. Your map only lists what you own.
- **Event types must be globally unique.** Two apps can't share a type — prefix
  every type with your app `name` (`note.add`, `poll.vote`).
- `meta` carries `{ id, ts }` where `id` is the *server message id* (used for
  dedupe — see Invariants) and `ts` the sender's send time. You rarely need it.

### Collection helpers

Most apps fold into a list of `{ id, … }` items. Import these from `../apps.js`
and your reducer is correct by construction — every op returns a **new array**,
and `addItem` **dedupes by id**:

```js
addItem(list, item)        // append item unless its id is already present; always a fresh array
updateItem(list, id, patch)// replace matching item with { ...item, ...patch }
removeItem(list, id)       // drop the matching item
```

Because `addItem` always returns a fresh array, you can `.sort()` its result in
place safely:

```js
"remind.add": (s, e) => {
  if (!e.id || !e.text || !e.when) return s;
  const items = addItem(s.items, { id: e.id, text: e.text, when: e.when, fired: false });
  items.sort((a, b) => a.when - b.when); // safe: items is a fresh copy
  return { items };
},
```

Not every fold is a flat list. `poll.js` keeps a per-poll `votes` map and writes
it with a manual immutable update — the helpers are a convenience, not a
requirement. When you go custom, keep it pure:

```js
"poll.vote": (s, e) =>
  ({ polls: s.polls.map((p) => (p.id === e.pollId ? { ...p, votes: { ...p.votes, [e.uid]: e.choice } } : p)) }),
```

## Emitting events — and the three free fields

You create events with `ctx.emit(event)`. The event needs a `type` and whatever
data your reducer reads. **Mint `ctx.id()` once for a new entity** and reuse that
id in follow-up events (done / remove / vote):

```js
ctx.emit({ type: "note.add", id: ctx.id(), text });  // new entity → new id
ctx.emit({ type: "note.remove", id: item.id });      // follow-up → the existing id
```

Three fields are **added for you** by the transport on every emit — don't set
them yourself, just read them in your reducer:

| field    | value |
| -------- | ----- |
| `e.name` | the sender's screen name |
| `e.ts`   | the send time (epoch ms) — use this for sorting, not `Date.now()` |
| `e.uid`  | the sender's user id — e.g. `poll.vote` keys votes by `e.uid` |

Encryption is automatic: `emit` encrypts the event to the thread key and sends it
as a normal message. You never touch keys, and never send plaintext to the
server.

## `ctx` — what a handler and a render get

| member                | in            | what it does |
| --------------------- | ------------- | ------------ |
| `ctx.emit(event)`     | anywhere      | Emit a typed event (encrypted + sent). Returns `Promise<boolean>`. |
| `ctx.id()`            | anywhere      | A fresh unique id for a new entity. |
| `ctx.me`              | anywhere      | The current user's id. |
| `ctx.getState()`      | anywhere      | The app's latest folded state for this thread. |
| `ctx.threadId`        | anywhere      | The thread the app is acting in. |
| `ctx.interval(fn,ms)` | render only   | A ticker the framework stops for you on redraw / reset. |
| `ctx.onCleanup(fn)`   | render only   | Run `fn` before the next redraw or on thread reset. |

`ctx.interval` is how `remind.js` keeps its relative labels live and fires due
reminders without leaking a timer — never call `setInterval` directly in a
render, or you'll leak one per redraw.

## Rendering a surface

`render(state, el, ctx)` is called whenever state changes. The framework clears
`el` first, so **always rebuild from `state`** — don't diff.

- **Personal** apps render full-pane: `el` is the thread view. Usually an add
  form on top, then the list.
- **Shared** apps render a panel above the chat feed. **Render nothing when state
  is empty** (just `return`) so the panel collapses until there's something to
  show. See `poll.js`.
- **Never `innerHTML` user content.** Build nodes with `createElement` and set
  text with `textContent`. `innerHTML` is only OK for static in-code strings.
- Style with the theme's CSS variables (`--ink`, `--muted`, `--accent`,
  `--border`, `--panel`, `--bubble-them`, …) so the app follows light/dark.

### Optional: `messageAction(msg)`

Contribute an item to a chat message's long-press / hover menu. Given the
decrypted message `{ text, from }`, return `{ label, glyph, run(ctx) }` to offer
the action, or `null` to sit this message out. The `run` gets a `ctx` already
bound to your app-thread (for a personal app), so the action files into *your*
app. This is how `bookmarks.js` offers "Save link" on any message with a link:

```js
// import { firstLink } from "../format.js";
messageAction(msg) {
  const url = firstLink(msg.text || "");
  if (!url) return null;
  return {
    label: "Save link",
    glyph: "🔖",
    run(ctx) {
      ctx.emit({ type: "bookmark.add", id: ctx.id(), url, from: msg.from || "" });
    },
  };
},
```

### Optional: `renderEvent(event, meta)`

Return a DOM node to show an inline line in the message feed for one of your
events (e.g. "Poll created"), or `null` to keep it silent. Most apps return
nothing and render only in their surface.

## Invariants (the things that fail silently if you skip them)

1. **Idempotent fold.** The message window is re-folded from scratch on every
   thread reopen, so folding the same add twice must produce one item. `addItem`
   handles this by deduping on `id`; a custom fold must dedupe too. (The
   framework also skips re-folding the same *server message* within a session,
   but that doesn't cover a genuinely duplicated emit — dedupe on your entity id.)
2. **Pure, immutable reducers.** Never mutate prior state. The collection helpers
   return fresh arrays; if you go custom, spread (`{ ...obj }`, `[...arr]`).
3. **Don't set `name` / `ts` / `uid` on emit** — the transport injects them.
   Setting `ts: Date.now()` is dead code (the transport overwrites it).
4. **Namespace event types** with your app `name`; they're globally unique.
5. **Never `innerHTML` user content** — `textContent` / DOM nodes only.
6. **Shared apps render nothing when empty** so their panel collapses.
7. **You never touch the server or keys.** If you find yourself wanting to store
   or fetch state, you've taken a wrong turn: emit an event and fold it.

## Testing

Pure logic (reducers, parsers) is unit-tested in Node — see `test/apps.test.mjs`.
Import the app object and test its synthesised reducer directly:

```js
import { app as noteApp } from "../web/static/apps/note.js";
const reduce = noteApp.reduce;
// reduce(undefined, { type: "note.add", id: "a", text: "hi" }) → { items: [ … ] }
```

Keep any non-trivial parsing pure and exported (like `parseReminder` in
`remind.js`) so it's testable without the DOM.

## Shipping checklist

- [ ] `web/static/apps/<name>.js` — one file, self-contained (logic + styles).
- [ ] `import "/static/apps/<name>.js";` added in `web/static/chat.js`.
- [ ] `node --check web/static/apps/<name>.js` passes.
- [ ] Reducer / parser tests added to `test/apps.test.mjs`; `npm test` green.
- [ ] A user-facing changelog entry in `changelog/<date>-<slug>.md`.
- [ ] No trailing whitespace; user content rendered with `textContent`.
```
