// Mini-apps: small client-side programs that trade typed events over the same
// end-to-end-encrypted thread stream chat uses. The server only ever sees
// ciphertext, so it can't route or run app logic — an app lives entirely in the
// browser and derives its state by folding the thread's event stream. In other
// words: the encrypted thread log IS the app's database.
//
// An app is four small things:
//   - commands   it registers (`/todo …`) that emit events
//   - event types it owns (`todo.add`) — carried as `type` inside the payload,
//     exactly like a chat message's type, so old clients that don't know the app
//     simply ignore them
//   - a reducer  (state, event) → state, folded over the thread's events
//   - a surface  where its state renders (a panel above the feed today; an
//     optional inline line in the message stream via renderEvent)
//
// State is folded from the messages currently loaded for a thread (the "window"
// the client already holds). That's enough to prove the model; a later snapshot
// blob can make state survive reload/late-join without re-folding history — the
// reducer shape here is deliberately snapshot-ready.

const apps = [];
const typeOwner = new Map(); // event type → owning app
const commandOwner = new Map(); // "/todo" → owning app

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
.app-line { align-self: center; font-size: 12px; color: var(--muted); padding: 4px 0; text-align: center; }`,
);

// defineApp registers a mini-app. Called at module load by each app file. An app
// may carry a `styles` string; it's injected once so the app is a single file.
export function defineApp(spec) {
  const app = { surface: "none", types: [], commands: {}, ...spec };
  apps.push(app);
  for (const t of app.types) typeOwner.set(t, app);
  for (const name of Object.keys(app.commands)) commandOwner.set(name, app);
  injectStyles(app.name, app.styles);
  return app;
}

// isAppType reports whether some app owns this payload type — i.e. this message
// is an app event to fold, not a chat bubble to render.
export function isAppType(type) {
  return type != null && typeOwner.has(type);
}

// ---- per-thread state: threadId → (appName → reducerState) --------------

const store = new Map();
const foldedIds = new Map(); // threadId → Set(server message id) already folded

function threadStore(threadId) {
  let m = store.get(threadId);
  if (!m) {
    m = new Map();
    store.set(threadId, m);
  }
  return m;
}

// resetThread drops a thread's folded state (and the folded-id set) so its window
// can be re-folded from scratch — called before a fresh feed build (openThread).
export function resetThread(threadId) {
  store.delete(threadId);
  foldedIds.delete(threadId);
}

export function appStateFor(threadId, appName) {
  return threadStore(threadId).get(appName);
}

// foldEvent routes a decrypted app-event payload into its owning app's reducer and
// stores the new state. Returns the owning app (so the caller can refresh its
// surface / render an inline line), or null if no app owns the type OR this exact
// message was already folded. Dedup is keyed on the unique server message id
// (meta.id): the message window gets re-read on every thread re-open (catch-up),
// so folding MUST be idempotent — otherwise each reopen re-adds every item.
export function foldEvent(threadId, event, meta) {
  const app = typeOwner.get(event.type);
  if (!app || !app.reduce) return null;
  const mid = meta && meta.id;
  if (mid != null) {
    let seen = foldedIds.get(threadId);
    if (!seen) foldedIds.set(threadId, (seen = new Set()));
    if (seen.has(mid)) return null; // already folded this message — skip (no dup)
    seen.add(mid);
  }
  const states = threadStore(threadId);
  const prev = states.has(app.name) ? states.get(app.name) : undefined;
  states.set(app.name, app.reduce(prev, event, meta || {}));
  return app;
}

// ---- emit transport: how an app event reaches the wire ------------------
// chat.js owns the keys/socket, so it injects the transport rather than apps.js
// reaching into crypto/ws. transport(threadId, event) → Promise<boolean>.

let transport = null;
export function setEmitTransport(fn) {
  transport = fn;
}

function makeCtx(threadId) {
  return {
    threadId,
    // Emit a typed event into the thread (encrypted + sent as a normal message).
    emit: (event) => (transport ? transport(threadId, event) : Promise.resolve(false)),
    // A stable unique id for app entities (todo items, etc).
    id: () => crypto.randomUUID(),
  };
}

// ---- commands -----------------------------------------------------------

// parseCommand splits "/todo buy milk" into {name:"/todo", args:"buy milk"}, or
// returns null when the text isn't a registered command (no leading "/", or the
// first word isn't owned by any app — so "/unknown …" falls through to chat).
export function parseCommand(text) {
  if (!text || text[0] !== "/") return null;
  const sp = text.indexOf(" ");
  const name = sp === -1 ? text : text.slice(0, sp);
  if (!commandOwner.has(name)) return null;
  return { name, args: sp === -1 ? "" : text.slice(sp + 1).trim() };
}

// runCommand executes a slash command against a thread. Returns true when the
// text was a handled command (so the caller skips the normal chat send).
export function runCommand(text, threadId) {
  const cmd = parseCommand(text);
  if (!cmd) return false;
  commandOwner.get(cmd.name).commands[cmd.name](cmd.args, makeCtx(threadId));
  return true;
}

// The registered command names (e.g. ["/todo"]) — for typeahead / help later.
export function commandNames() {
  return [...commandOwner.keys()];
}

// ---- surfaces -----------------------------------------------------------

// renderInline asks the owning app for a stream line (a DOM node) representing an
// event, or null if the event should be silent in the feed. Used by appendMessage
// to give app events an optional presence in the message stream.
export function renderInline(app, event, meta) {
  if (!app || !app.renderEvent) return null;
  return app.renderEvent(event, meta || {});
}

// renderSurfaces (re)draws every panel-surface app for a thread into `mount`
// (the #app-surface element). Each app gets its own container; an app that has no
// state renders nothing, so the container (and the surface) collapse via CSS.
export function renderSurfaces(threadId, mount) {
  if (!mount) return;
  const ctx = makeCtx(threadId);
  for (const app of apps) {
    if (app.surface !== "panel" || !app.render) continue;
    let el = mount.querySelector(`.app-panel[data-app="${app.name}"]`);
    if (!el) {
      el = document.createElement("section");
      el.className = "app-panel";
      el.dataset.app = app.name;
      mount.appendChild(el);
    }
    el.textContent = "";
    app.render(appStateFor(threadId, app.name), el, ctx);
  }
}
