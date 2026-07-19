// askparent.js — a family request box. A kid asks ("can I have a friend over
// Saturday?"), a parent taps ✅ Approve or 🚫 Decline, and everyone sees the
// answer. Add it to the family group and it reads as a companion: an Interface
// view (Waiting / Decided) and a Chat view (each ask, each decision) folded from
// the one shared log. A small VIEWER-AWARE touch (DESIGN.md § Level 1): the
// person who asked doesn't see the Approve/Decline buttons on their OWN request
// — just a "waiting" note — so nobody rubber-stamps themselves.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, updateItem } from "../apps.js";

const N = namespace("askparent");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const VALID = { approved: 1, declined: 1 };

export const app = defineApp({
  name: "askparent",
  title: "Ask a Parent",
  glyph: "🙋",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are plain string literals so the static linter can see them;
  // handlers use ctx.ev(...) so the two never drift. Every key is prefixed with
  // the app name — hard rule 2.
  events: {
    // A new request, always starts "pending". `by` is who asked (from e.name —
    // never set on emit).
    "askparent.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 200), by: e.name || "Someone", byUid: e.uid || "", status: "pending", ts: e.ts || 0, decidedBy: "" }) }
        : s,
    // A parent decides: status becomes approved/declined, decidedBy records who
    // (from e.name). Malformed status → unchanged.
    "askparent.decide": (s, e) =>
      e.id && VALID[e.status]
        ? { items: updateItem(s.items, e.id, { status: e.status, decidedBy: e.name || "A parent" }) }
        : s,
  },

  commands: {
    "/ask": { desc: "Ask a parent for something", args: "<request>", run: (a, ctx) => askCmd(a, ctx) },
  },
  defaultCommand: "/ask",
  composerPlaceholder: "Ask for something…",

  // Companion: an ask reads as an action line; a decision reads as a bubble.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: `asked: ${e.text}`, action: true };
    if (e.type === N.ev("decide") && VALID[e.status] && e.text) {
      const word = e.status === "approved" ? "Approved" : "Declined";
      return { text: `${word}: ${e.text}` };
    }
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.askparent-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.askparent-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.askparent-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.askparent-hero-txt { flex:1; min-width:0; }
.askparent-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.askparent-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.askparent-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.askparent-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.askparent-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.askparent-field::placeholder { color:var(--muted); }
.askparent-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.askparent-btn:hover { filter:brightness(1.05); }
.askparent-btn:active { transform:scale(.97); }
.askparent-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.askparent-btn.icon { min-width:44px; padding:0; font-size:18px; }
.askparent-btn:disabled { opacity:.45; cursor:default; }
.askparent-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.askparent-row { display:flex; align-items:center; gap:12px; }
.askparent-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.askparent-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.askparent-empty-glyph { font-size:44px; line-height:1; }
.askparent-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.askparent-empty-hint { font-size:13px; max-width:26ch; }
.askparent-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .askparent-app *, .askparent-app *::before, .askparent-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.askparent-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; }
.askparent-req { display:flex; flex-direction:column; gap:10px; }
.askparent-req-text { font-size:15px; overflow-wrap:anywhere; }
.askparent-req-meta { font-size:11.5px; color:var(--muted); display:flex; align-items:center; gap:6px; }
.askparent-actions { display:flex; gap:8px; }
.askparent-decide { flex:1; min-height:44px; border-radius:12px; border:1px solid var(--border);
  background:var(--bg); color:var(--ink); font-size:14px; font-weight:650; cursor:var(--ui-cursor, pointer);
  display:inline-flex; align-items:center; justify-content:center; gap:6px; transition:transform .12s ease; }
.askparent-decide:active { transform:scale(.97); }
.askparent-decide.approve { background:var(--accent); color:var(--accent-ink); border-color:var(--accent); }
.askparent-status { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  font-size:12px; font-weight:700; }
.askparent-status.approved { background:color-mix(in srgb, var(--accent) 22%, transparent); color:var(--ink); }
.askparent-status.declined { background:var(--bubble-them); color:var(--muted); }
.askparent-decided .askparent-req-text { color:var(--muted); }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])];
    const pending = items.filter((i) => i.status === "pending").sort((a, b) => b.ts - a.ts);
    const decided = items.filter((i) => i.status !== "pending").sort((a, b) => b.ts - a.ts);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "askparent-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "askparent-hero";
    const hg = document.createElement("span"); hg.className = "askparent-hero-glyph"; hg.textContent = "🙋";
    const htxt = document.createElement("div"); htxt.className = "askparent-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "askparent-hero-title"; h1.textContent = "Ask a Parent";
    const sub = document.createElement("div"); sub.className = "askparent-hero-sub";
    sub.textContent = pending.length
      ? `${plural(pending.length, "request", "requests")} waiting`
      : items.length ? "All caught up — nothing waiting" : "Ask for something below";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body
    const scroll = document.createElement("div"); scroll.className = "askparent-scroll";

    if (!items.length) {
      const e = document.createElement("div"); e.className = "askparent-empty";
      const g = document.createElement("div"); g.className = "askparent-empty-glyph"; g.textContent = "🙋";
      const t = document.createElement("div"); t.className = "askparent-empty-title"; t.textContent = "No requests yet";
      const h = document.createElement("div"); h.className = "askparent-empty-hint";
      h.textContent = "Ask for something below, or type /ask can I stay up late from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      if (pending.length) {
        const sec = document.createElement("div"); sec.className = "askparent-section";
        sec.textContent = `Waiting · ${pending.length.toLocaleString()}`;
        scroll.appendChild(sec);
        for (const it of pending) scroll.appendChild(pendingCard(it, ctx));
      }
      if (decided.length) {
        const sec = document.createElement("div"); sec.className = "askparent-section";
        sec.textContent = `Decided · ${decided.length.toLocaleString()}`;
        scroll.appendChild(sec);
        for (const it of decided) scroll.appendChild(decidedCard(it));
      }
    }
    root.appendChild(scroll);

    // Composer — NO <form> submission: the sandbox has no allow-forms, so a real
    // submit logs "Blocked form submission" even when preventDefault'd. Use a
    // plain container + type="button" + onclick, and wire Enter via keydown.
    const bar = document.createElement("div"); bar.className = "askparent-bar";
    const input = document.createElement("input"); input.className = "askparent-field";
    input.placeholder = "Ask for something…"; input.setAttribute("aria-label", "Ask a parent for something"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "askparent-btn"; addBtn.textContent = "Ask";
    const submit = () => {
      const text = input.value.trim();
      if (!text) return;
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
      input.value = ""; input.focus();
    };
    addBtn.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    bar.append(input, addBtn);
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function pendingCard(it, ctx) {
  const card = document.createElement("div"); card.className = "askparent-card askparent-req";
  const text = document.createElement("div"); text.className = "askparent-req-text"; text.textContent = it.text;
  const meta = document.createElement("div"); meta.className = "askparent-req-meta";
  meta.textContent = `from ${it.by}`;
  card.append(text, meta);
  // Viewer-aware (DESIGN.md § Level 1): the person who ASKED can't decide their
  // own request, so their own client shows a waiting note instead of the
  // controls — everyone else gets Approve/Decline. A courtesy gate (the state
  // is shared), but it keeps the asker from rubber-stamping themselves.
  if (it.byUid && it.byUid === ctx.me) {
    const waiting = document.createElement("div"); waiting.className = "askparent-req-meta";
    waiting.textContent = "⏳ Waiting for a grown-up to decide";
    card.appendChild(waiting);
  } else {
    const actions = document.createElement("div"); actions.className = "askparent-actions";
    const approve = document.createElement("button");
    approve.type = "button"; approve.className = "askparent-decide approve";
    approve.textContent = "✅ Approve"; approve.setAttribute("aria-label", `Approve: ${it.text}`);
    approve.onclick = () => ctx.emit({ type: ctx.ev("decide"), id: it.id, status: "approved" });
    const decline = document.createElement("button");
    decline.type = "button"; decline.className = "askparent-decide";
    decline.textContent = "🚫 Decline"; decline.setAttribute("aria-label", `Decline: ${it.text}`);
    decline.onclick = () => ctx.emit({ type: ctx.ev("decide"), id: it.id, status: "declined" });
    actions.append(approve, decline);
    card.appendChild(actions);
  }
  return card;
}

function decidedCard(it) {
  const card = document.createElement("div"); card.className = "askparent-card askparent-req askparent-decided";
  const text = document.createElement("div"); text.className = "askparent-req-text"; text.textContent = it.text;
  const meta = document.createElement("div"); meta.className = "askparent-req-meta";
  const status = document.createElement("span");
  status.className = "askparent-status " + it.status;
  status.textContent = it.status === "approved" ? "✅ Approved" : "🚫 Declined";
  const who = document.createElement("span");
  who.textContent = `by ${it.decidedBy || "a parent"} · asked by ${it.by}`;
  meta.append(status, who);
  card.append(text, meta);
  return card;
}

function askCmd(args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: "Usage: /ask <request> — e.g. /ask can I have ice cream" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
  ctx.reply({ text: `Asked 🙋 — “${text}”. A parent will decide.`, short: "asked a parent" });
}
