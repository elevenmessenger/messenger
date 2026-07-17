// The Status board — the reference SPACE-WIDE webhook consumer (#610,
// docs/webhooks.md). Its group-local twin is deploys.js; this is the other axis:
// a webhook whose events belong to EVERYONE in the space, folded into one shared
// board every member can pull up.
//
// The shape mirrors gif.js, the reference "implicitly space-placed" app: it is
// `places:["space"]` + `listed:false`, so its one shared copy simply IS the
// space's (no Add button, no install step — apps.js instanceThread resolves the
// space thread on first use), and — crucially — staying unlisted keeps it out of
// `listedApps()`, so it does NOT flip /help's `spacey`/@everyone clause the way a
// listed space app would. `/status` opens a command panel (the proven ctx.panel
// path) showing the current state of every service a monitoring webhook reports.
//
// Set a webhook's namespace to "status" and its target to the whole space, and
// each POST becomes a `webhooks.status` event this app folds. A payload names a
// service and its state; the board keeps the LATEST state per service.
import { defineApp, namespace, appStateFor } from "../apps.js";

const N = namespace("status");

const HOOK_TYPE = "webhooks.status";

// The webhook body is an outside monitor's JSON — not a contract. Read it
// defensively: pull a service name and a state string from the common field
// names, and fall back to recording the delivery under "service" so an unknown
// shape is still visible rather than dropped.
function readStatus(e) {
  const req = e.req || {};
  let service = "";
  let state = "";
  if (req.body && !req.body_b64) {
    try {
      const p = JSON.parse(req.body);
      service = String(p.service ?? p.name ?? p.check ?? p.host ?? "");
      state = String(p.status ?? p.state ?? p.health ?? "");
    } catch {} // not JSON, or not a shape we know — still a real delivery
  }
  return { service: service.trim(), state: state.trim(), ts: e.ts || 0 };
}

const UP_RE = /^(up|ok|operational|healthy|online|green|pass(ed)?|success)$/i;
const DOWN_RE = /^(down|fail(ed|ure)?|error|critical|offline|red|outage)$/i;
// A third, deliberately distinct bucket for "degraded/warning" — anything named
// that reads as trouble-but-not-out; unknown strings fall here too, honestly.
const level = (s) => (DOWN_RE.test(s) ? "down" : UP_RE.test(s) ? "up" : "warn");
const MARK = { up: "🟢", down: "🔴", warn: "🟠" };
const WORD = { up: "operational", down: "down", warn: "degraded" };

export const app = defineApp({
  name: "statusboard",
  title: "Status",
  glyph: "🚦",
  // Implicitly space-placed, exactly like gif: one shared copy that IS the
  // space's, no install step, and unlisted so /help's @everyone clause stays off.
  places: ["space"],
  listed: false,

  initialState: () => ({ services: {} }),

  events: {
    // The board holds the LATEST state per service. Events fold in message order
    // (snapshot + catch-up walk ids ascending), so a plain overwrite lands the
    // newest report — and re-folding the window can't change the result, which
    // keeps it idempotent alongside the framework's per-message-id dedup.
    [HOOK_TYPE]: (s, e) => {
      const d = readStatus(e);
      const key = d.service || "(unnamed)";
      return { services: { ...s.services, [key]: { state: d.state, level: level(d.state), ts: d.ts } } };
    },
  },

  // The reachable surface: /status opens a panel in whatever chat you typed it
  // in, reading the shared space state. Because the app is space-placed, ctx is
  // bound to the space thread, so ctx.getState() IS the space-wide board.
  commands: {
    "/status": {
      desc: "show the status of every monitored service",
      run(_args, ctx) {
        const opened = ctx.panel({
          title: "Service status",
          render(el) {
            paintBoard(el, ctx.getState());
          },
        });
        if (!opened) ctx.reply({ text: "Open a chat to use /status." });
      },
    },
  },

  // Silent in chat by default — same rule as deploys.js: no groupFeedMessage /
  // preview / unread. A status flap shouldn't spam the space; the board is where
  // you look. (Space-thread events don't project into a feed anyway, but keeping
  // the hooks absent means the same is true if this app is ever chat-placed.)

  styles: `
.${N.cls("board")} { min-width: 240px; max-width: 420px; }
.${N.cls("empty")} { color: var(--muted); font-size: 13px; line-height: 1.5; padding: 8px 2px; }
.${N.cls("list")} { list-style: none; margin: 0; padding: 0; }
.${N.cls("row")} { display: flex; align-items: baseline; gap: 8px; padding: 7px 2px; border-bottom: 1px solid var(--border); }
.${N.cls("row")}:last-child { border-bottom: none; }
.${N.cls("mark")} { flex: 0 0 auto; font-size: 13px; }
.${N.cls("name")} { flex: 1 1 auto; min-width: 0; font-size: 14px; font-weight: 600; overflow-wrap: anywhere; }
/* State is never colour alone (CLAUDE.md): the glyph + the word both carry it. */
.${N.cls("state")} { flex: 0 0 auto; font-size: 12px; color: var(--muted); }
.${N.cls("when")} { flex: 0 0 auto; font-size: 11px; color: var(--muted); font-variant-numeric: tabular-nums; }
`,

  // The persistent surface, shown only if this app is ever space-INSTALLED with
  // a band row (dev, PLACES_UI on). The panel and this share paintBoard, so both
  // views fold from the same space log — one source of truth.
  render(state, el) {
    const board = document.createElement("div");
    board.className = N.cls("board");
    paintBoard(board, state);
    el.appendChild(board);
  },
});

// Draw the board from state, newest-changed first. Pure DOM (never innerHTML —
// service names come from an outside service).
function paintBoard(el, state) {
  el.textContent = "";
  const services = (state && state.services) || {};
  const names = Object.keys(services);

  if (!names.length) {
    const empty = document.createElement("p");
    empty.className = N.cls("empty");
    empty.textContent =
      "No status reports yet. In Webhooks, create one with the namespace “status” pointed at the whole space, and have your monitor POST { service, status } to its URL.";
    el.appendChild(empty);
    return;
  }

  names.sort((a, b) => (services[b].ts || 0) - (services[a].ts || 0));
  const list = document.createElement("ul");
  list.className = N.cls("list");
  for (const name of names) {
    const svc = services[name];
    const row = document.createElement("li");
    row.className = N.cls("row");

    const mark = document.createElement("span");
    mark.className = N.cls("mark");
    mark.textContent = MARK[svc.level] || "•";

    const label = document.createElement("span");
    label.className = N.cls("name");
    label.textContent = name;

    const state = document.createElement("span");
    state.className = N.cls("state");
    // Prefer the service's own word (e.g. "degraded"), else our normalised one.
    state.textContent = svc.state || WORD[svc.level] || "unknown";

    const when = document.createElement("time");
    when.className = N.cls("when");
    if (svc.ts) {
      when.dateTime = new Date(svc.ts).toISOString();
      when.textContent = new Date(svc.ts).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
    }

    row.append(mark, label, state, when);
    list.appendChild(row);
  }
  el.appendChild(list);
}

// Exported for tests (the reducer is reachable via app.reduce; this exposes the
// board's read the panel uses).
export function boardFor(threadId) {
  return appStateFor(threadId, "statusboard");
}
