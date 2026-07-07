// sandbox.js — the HOST side of member-built apps (docs/member-apps.md).
//
// A member app is user content, not admin-vetted code, so the page never runs
// it. Instead each member app registers a PROXY through the ordinary mini-app
// framework — so it appears in New chat's Apps list, gets a personal thread,
// folds events, and snapshots like any app — while the untrusted code itself
// runs only inside an opaque-origin <iframe sandbox="allow-scripts"> pointed
// at /app-sandbox (no cookies, no storage, no parent DOM, no network; see
// memberapps.go for the frame's CSP).
//
// The proxy's fold is a trusted, generic queue: every wire event of the app's
// types appends to `pend`. The frame folds those events with the app's real
// (untrusted) reducer and reports folded state back; the host then swaps the
// report in as `v` and trims `pend` (installMemberAppState in apps.js). At
// every moment `v + pend` IS the fold at the thread's snapshot horizon, so
// the framework's snapshot machinery persists sandboxed state unchanged.
//
// Trust rules enforced here, on every message out of a frame:
//   - an app may only emit/schedule events of its OWN manifest types (all
//     prefixed "<name>." — it can't spoof chat.*, another app, or a bare
//     text message);
//   - events are deep-sanitized: plain JSON data only, no __proto__ keys, no
//     injected name/ts/uid, notices clamped to plain strings with no action
//     chips, hard size caps, a rate limit;
//   - state reports are size-capped and JSON-normalized.
// Nothing else crosses: no keys, no tokens, no other threads' data, no DOM.

import { defineApp, appByName, isAppType, installMemberAppState } from "./apps.js";
import { decrypt } from "./crypto.js";

// How many queued-but-unfolded events a proxy retains while no frame is alive
// to fold them (the frame drains the queue whenever the app is open). Beyond
// the cap the oldest are dropped and the state flagged, so a pathological
// backlog degrades visibly instead of growing without bound.
const MAX_PEND = 500;

// Caps on what a frame may hand us (the server's blob cap is 64 KB and the
// thread-state cap 256 KB — stay comfortably inside both).
const MAX_EVENT_JSON = 32 * 1024;
const MAX_STATE_JSON = 200 * 1024;
const EMIT_BURST = 30; // emits allowed per window…
const EMIT_WINDOW_MS = 10_000; // …per this window

// The theme custom properties forwarded into frames — the same table
// docs/building-member-apps.md promises authors.
const THEME_VARS = [
  "--bg", "--panel", "--sidebar", "--ink", "--muted", "--border",
  "--accent", "--accent-ink", "--link", "--bubble-me", "--bubble-me-ink",
  "--bubble-them", "--danger", "--warn", "--radius", "--shadow",
  "--font-display", "--ui-cursor",
];

// ---- manifest + event validation (pure; unit-tested in Node) --------------

const NAME_RE = /^[a-z][a-z0-9-]{1,23}$/;
const TYPE_TAIL_RE = /^[a-z0-9_-]{1,40}(\.[a-z0-9_-]{1,40})*$/;

// validateManifest checks a decrypted member-app manifest and returns an
// error string, or null when it's sound. The manifest is untrusted (any
// member can deploy a blob), so nothing here is advisory: the proxy registers
// exactly and only what validates.
export function validateManifest(m) {
  if (!m || typeof m !== "object") return "manifest missing";
  if (m.v !== 1) return "unsupported manifest version";
  if (typeof m.name !== "string" || !NAME_RE.test(m.name)) return "bad app name";
  if (typeof m.title !== "string" || !m.title.trim() || m.title.length > 40) return "bad title";
  if (typeof m.glyph !== "string" || !m.glyph || m.glyph.length > 8) return "bad glyph";
  if (m.scope !== undefined && m.scope !== "personal") return "only personal member apps are supported";
  if (!Array.isArray(m.types) || m.types.length < 1 || m.types.length > 64) return "bad types list";
  for (const t of m.types) {
    if (typeof t !== "string" || !t.startsWith(m.name + ".")) return `event type "${t}" must be prefixed "${m.name}."`;
    if (!TYPE_TAIL_RE.test(t.slice(m.name.length + 1))) return `bad event type "${t}"`;
  }
  return null;
}

const BAD_KEYS = new Set(["__proto__", "constructor", "prototype"]);

// cleanJSON deep-copies untrusted structured data into plain JSON values:
// objects/arrays/strings/finite numbers/booleans/null only, hostile keys
// rejected, depth-bounded. Returns undefined when the value can't be accepted.
export function cleanJSON(v, depth = 0) {
  if (depth > 8) return undefined;
  if (v === null) return null;
  const t = typeof v;
  if (t === "string") return v.length > 8192 ? undefined : v;
  if (t === "number") return Number.isFinite(v) ? v : undefined;
  if (t === "boolean") return v;
  if (Array.isArray(v)) {
    if (v.length > 1024) return undefined;
    const out = [];
    for (const it of v) {
      const c = cleanJSON(it, depth + 1);
      if (c === undefined) return undefined;
      out.push(c);
    }
    return out;
  }
  if (t === "object") {
    const out = {};
    for (const k of Object.keys(v)) {
      if (BAD_KEYS.has(k) || k.length > 64) return undefined;
      const c = cleanJSON(v[k], depth + 1);
      if (c === undefined) return undefined;
      out[k] = c;
    }
    return out;
  }
  return undefined; // functions, symbols, bigints, undefined
}

// sanitizeAppEvent admits an event a frame wants on the wire: its own types
// only, clean JSON, no transport-injected fields, notice reduced to plain
// clamped strings (never action chips), and a total size cap. Returns the
// cleaned event or null.
export function sanitizeAppEvent(appName, ownedTypes, event) {
  const e = cleanJSON(event);
  if (!e || typeof e !== "object" || Array.isArray(e)) return null;
  if (typeof e.type !== "string" || !e.type.startsWith(appName + ".")) return null;
  if (ownedTypes && !ownedTypes.includes(e.type)) return null;
  delete e.name; // the transport injects these; a frame must not choose them
  delete e.ts;
  delete e.uid;
  if (e.notice !== undefined) {
    const n = e.notice;
    if (!n || typeof n !== "object" || Array.isArray(n)) return null;
    e.notice = {
      title: String(n.title || "").slice(0, 120),
      body: String(n.body || "").slice(0, 400),
    };
  }
  try {
    if (JSON.stringify(e).length > MAX_EVENT_JSON) return null;
  } catch {
    return null;
  }
  return e;
}

// ---- the proxy app ---------------------------------------------------------

// One shared stylesheet for every sandbox mount (injected once).
function injectSandboxStyles() {
  if (typeof document === "undefined" || document.getElementById("sandbox-style")) return;
  const st = document.createElement("style");
  st.id = "sandbox-style";
  st.textContent = `
.sandbox-pane { display: flex; flex-direction: column; height: 100%; }
.sandbox-note { padding: 8px 12px; font-size: 13px; color: var(--muted); border-bottom: 1px solid var(--border); }
.sandbox-note.err { color: var(--danger); }
.sandbox-frame { flex: 1 1 auto; width: 100%; border: 0; display: block; }
`;
  document.head.appendChild(st);
}

// Live mounts: iframe element → mount record. One global listener routes each
// frame's "ready" (sent on load AND on reload — a parked pane's iframe reloads
// when it re-enters the DOM) to its record and (re-)initialises the bridge.
const mounts = new Map();

function themeSnapshot() {
  const cs = getComputedStyle(document.documentElement);
  const vars = {};
  for (const k of THEME_VARS) {
    const v = cs.getPropertyValue(k);
    if (v) vars[k] = v.trim();
  }
  return {
    vars,
    font: getComputedStyle(document.body).font || "",
    dark: (cs.colorScheme || "").includes("dark"),
  };
}

function seedFrom(state) {
  const s = state || {};
  return { v: s.v === undefined ? null : s.v, vUpTo: s.vUpTo || 0, pend: s.pend || [] };
}

// initMount is driven by the iframe's `load` event (see registerMemberApp),
// NOT by a postMessage from the frame. That distinction is load-bearing: a
// `load` event fires only on a genuine document (re)load and cannot be forged
// by the code running inside the frame, whereas a `postMessage` "ready" can —
// so a hostile app could otherwise spam a fake ready to make the host swap to
// a fresh port the live frame never adopts, freezing event delivery. By the
// time the parent's `load` fires, the frame's module script has already run
// and installed its init listener, so posting the port here always lands.
function initMount(rec) {
  const chan = new MessageChannel();
  rec.port = chan.port1;
  rec.sent = new Set();
  rec.emits = []; // rate-limit timestamps
  rec.port.onmessage = (ev) => onFrameMessage(rec, ev);
  const state = rec.ctx.getState();
  const seed = seedFrom(state);
  for (const it of seed.pend) if (it && it.meta && it.meta.id != null) rec.sent.add(it.meta.id);
  rec.iframe.contentWindow.postMessage(
    {
      type: "lchat-sandbox-init",
      source: rec.app.memberApp.source,
      manifest: rec.app.memberApp.manifest,
      threadId: rec.ctx.threadId,
      me: { uid: rec.ctx.me, name: rec.ctx.meName },
      theme: themeSnapshot(),
      seed,
    },
    // The frame's origin is opaque, so "*" is the only addressable target;
    // the transferred port scopes the channel to exactly this frame.
    "*",
    [chan.port2],
  );
}

function note(rec, text, isErr) {
  let n = rec.el.querySelector(".sandbox-note");
  if (!text) {
    if (n) n.remove();
    return;
  }
  if (!n) {
    n = document.createElement("div");
    n.className = "sandbox-note";
    rec.el.prepend(n);
  }
  n.classList.toggle("err", !!isErr);
  n.textContent = text;
}

function onFrameMessage(rec, ev) {
  const m = ev.data;
  if (!m || typeof m !== "object") return;
  const app = rec.app;
  const ctx = rec.ctx;
  switch (m.type) {
    case "state": {
      const upTo = m.upTo;
      if (typeof upTo !== "number" || !Number.isFinite(upTo) || upTo < 0) return;
      const state = cleanJSON(m.state);
      if (state === undefined) return;
      try {
        if (JSON.stringify(state).length > MAX_STATE_JSON) {
          note(rec, "This app's state grew too large to save — recent changes may not persist.", true);
          return;
        }
      } catch {
        return;
      }
      installMemberAppState(ctx.threadId, app.name, state, upTo);
      break;
    }
    case "emit":
    case "ephemeral": {
      if (!allowSend(rec)) return;
      const e = sanitizeAppEvent(app.name, app.memberApp.manifest.types, m.event);
      if (!e) return;
      if (m.type === "emit") ctx.emit(e);
      else ctx.emitEphemeral(e);
      break;
    }
    case "schedule": {
      const seq = m.seq;
      if (!allowSend(rec)) {
        reply(rec, seq, null);
        return;
      }
      const e = sanitizeAppEvent(app.name, app.memberApp.manifest.types, m.event);
      const when = m.when;
      const sane =
        e && typeof when === "number" && Number.isFinite(when) &&
        when > Date.now() - 120_000 && when < Date.now() + 2 * 366 * 24 * 3600 * 1000;
      if (!sane) {
        reply(rec, seq, null);
        return;
      }
      ctx.schedule(e, when).then((sid) => reply(rec, seq, sid || null));
      break;
    }
    case "unschedule": {
      const sid = typeof m.sid === "string" && m.sid.length <= 64 ? m.sid : "";
      if (!sid || !allowSend(rec)) {
        reply(rec, m.seq, false);
        return;
      }
      Promise.resolve(ctx.unschedule(sid)).then((ok) => reply(rec, m.seq, !!ok));
      break;
    }
    case "error":
      note(rec, `App error: ${String(m.message || "unknown").slice(0, 200)}`, true);
      break;
  }
}

function reply(rec, seq, value) {
  if (rec.port && typeof seq === "number") rec.port.postMessage({ type: "rpc-reply", seq, value });
}

// allowSend is the shared rate limit on everything a frame may push to the
// wire (emit / ephemeral / schedule / unschedule) — a runaway or hostile app
// can't flood the server with the member's credentials.
function allowSend(rec) {
  const now = Date.now();
  rec.emits = rec.emits.filter((t) => now - t < EMIT_WINDOW_MS);
  if (rec.emits.length >= EMIT_BURST) {
    note(rec, "This app is sending too fast — some of its updates were dropped.", true);
    return false;
  }
  rec.emits.push(now);
  return true;
}

// The queue fold every proxy type shares: append, bounded. Dropping the
// oldest breaks v-continuity, so mark the state `lost` — the app still works
// forward, and the flag is visible for debugging. (The frame drains the
// queue whenever the app is open, so hitting the cap means hundreds of events
// arrived while this app was never once opened.)
function queueEvent(s, e, meta) {
  const pend = [...(s.pend || []), { e, meta: { id: meta && meta.id, ts: meta && meta.ts } }];
  if (pend.length > MAX_PEND) {
    return { v: s.v, vUpTo: s.vUpTo || 0, pend: pend.slice(pend.length - MAX_PEND), lost: true };
  }
  return { v: s.v, vUpTo: s.vUpTo || 0, pend, lost: s.lost };
}

// registerMemberApp validates and registers one decrypted member app as a
// sandbox proxy. Returns { ok: true } or { ok: false, reason }.
const registeredIds = new Set();
export function registerMemberApp({ id, manifest, source, author }) {
  const err = validateManifest(manifest);
  if (err) return { ok: false, reason: err };
  if (typeof source !== "string" || !source.trim() || source.length > 512 * 1024) {
    return { ok: false, reason: "bad source" };
  }
  if (registeredIds.has(id)) return { ok: false, reason: "already registered" };
  if (appByName(manifest.name)) return { ok: false, reason: `an app named "${manifest.name}" already exists` };
  for (const t of manifest.types) {
    if (isAppType(t)) return { ok: false, reason: `event type "${t}" is already owned by another app` };
  }

  const events = {};
  for (const t of manifest.types) events[t] = queueEvent;

  const app = defineApp({
    name: manifest.name,
    title: manifest.title,
    glyph: manifest.glyph,
    blurb: author ? `Built by ${author}` : "A member-built app",
    scope: "personal",
    incremental: true, // the iframe must survive re-renders; we pump instead
    initialState: () => ({ v: null, vUpTo: 0, pend: [] }),
    events,
    // memberApp marks the proxy (apps.js gates installMemberAppState on it)
    // and carries what the frame needs at init.
    memberApp: { id, source, manifest, author: author || "" },
    render(state, el, ctx) {
      injectSandboxStyles();
      el.classList.add("sandbox-pane");
      let iframe = el.querySelector("iframe.sandbox-frame");
      const fresh = !iframe;
      if (fresh) {
        iframe = document.createElement("iframe");
        iframe.className = "sandbox-frame";
        iframe.setAttribute("sandbox", "allow-scripts");
        iframe.setAttribute("allow", "");
        iframe.referrerPolicy = "no-referrer";
        iframe.src = "/app-sandbox";
      }
      let rec = mounts.get(iframe);
      if (!rec) {
        rec = { iframe, el, app, ctx, port: null, sent: new Set(), emits: [] };
        mounts.set(iframe, rec);
        // Drop records whose iframe left the DOM for good (thread switched,
        // pane rebuilt) so mounts can't grow unboundedly.
        for (const [f, r] of [...mounts]) {
          if (f !== iframe && !f.isConnected && r.el !== el) mounts.delete(f);
        }
      }
      if (fresh) {
        // Init on the (unforgeable) load event — fires on the first load AND
        // whenever the pane is re-inserted (which reloads the iframe with a
        // fresh document + a fresh port). Reset the port between loads so a
        // stale one is never used before re-init.
        iframe.addEventListener("load", () => {
          rec.port = null;
          initMount(rec);
        });
        el.appendChild(iframe);
      }
      rec.ctx = ctx; // renders hand us a fresh ctx; keep the newest
      rec.el = el;
      if (state && state.lost) {
        note(rec, "Some older activity couldn't be kept — this app may be missing items.", false);
      }
      // Pump: forward queued events the live frame hasn't seen. (No port yet
      // means the frame is still loading; init will carry them in the seed.)
      if (rec.port) {
        const batch = (state && state.pend ? state.pend : []).filter(
          (it) => it && it.meta && it.meta.id != null && !rec.sent.has(it.meta.id),
        );
        if (batch.length) {
          for (const it of batch) rec.sent.add(it.meta.id);
          rec.port.postMessage({ type: "events", batch });
        }
      }
    },
    ephemeral(event, ctx) {
      // Relay-only traffic of this app's types, forwarded into a live frame.
      for (const rec of mounts.values()) {
        if (rec.app === app && rec.port && rec.ctx.threadId === ctx.threadId) {
          rec.port.postMessage({ type: "ephemeral-in", event });
        }
      }
    },
  });
  registeredIds.add(id);
  return { ok: true, app };
}

// ---- boot-time loading ------------------------------------------------------

let loadInflight = null;

// loadMemberApps fetches, decrypts, and registers every deployed member app.
// Needs the instance key (member-app blobs are sealed under it); when the key
// hasn't arrived yet the call resolves and the shell retries from
// onInstanceKeyReady. authorName maps a user id to a display name for the
// "Built by …" byline (best-effort; may return "").
export async function loadMemberApps({ token, instanceKey, authorName }) {
  if (!instanceKey || loadInflight) return loadInflight;
  loadInflight = (async () => {
    try {
      const r = await fetch(`/api/member-apps?token=${encodeURIComponent(token)}`);
      if (!r.ok) return;
      const { apps } = await r.json();
      for (const entry of apps || []) {
        if (!entry || typeof entry.id !== "string" || registeredIds.has(entry.id)) continue;
        try {
          const doc = await decrypt(instanceKey, entry.blob);
          const res = registerMemberApp({
            id: entry.id,
            manifest: doc && doc.manifest,
            source: doc && doc.source,
            author: (authorName && authorName(entry.author_id)) || "",
          });
          if (!res.ok) console.warn(`member app ${entry.id} skipped: ${res.reason}`);
        } catch (e) {
          console.warn(`member app ${entry.id} failed to load:`, e);
        }
      }
    } catch (e) {
      console.error("member apps skipped:", e);
    } finally {
      loadInflight = null;
    }
  })();
  return loadInflight;
}
