// screentime.js — a screen-time bank for the family, kept in minutes. Kids earn
// minutes (read a chapter, empty the dishwasher — ＋ Earn) and spend them (a
// round of the game — − Spend); the tile up top shows how much each one has
// left. Add it to the family group (or keep it private) — everyone folds the
// same encrypted log, so a top-up on one phone shows on the others a moment
// later and the server only ever holds ciphertext. Companion shape: /screen Leo
// 30 read a chapter from any chat banks time, and each entry reads as an action
// line in the Chat view.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("screentime");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Minutes → "1h 20m", "45m", "0m", "−15m". The minus (an en-dash) leads a debt.
const dur = (m) => {
  const sign = m < 0 ? "−" : "";
  let a = Math.abs(Math.round(m));
  const h = Math.floor(a / 60), mm = a % 60;
  if (!a) return "0m";
  if (h && mm) return `${sign}${h.toLocaleString()}h ${mm}m`;
  if (h) return `${sign}${h.toLocaleString()}h`;
  return `${sign}${mm}m`;
};
// A ledger line always carries an explicit + or − so the sign is never colour
// alone (accessibility): +30m earned, −45m spent.
const signedDur = (m) => (m < 0 ? "−" : "+") + dur(Math.abs(m)).replace(/^[−+]/, "");

const dayKey = (ts) => { const d = new Date(ts); return `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`; };
const dayLabel = (ts) => {
  const d = new Date(ts), t = new Date();
  const same = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (same(d, t)) return "Today";
  if (same(d, y)) return "Yesterday";
  return d.toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
};

// Transient composer state (which way the toggle points) — module-level, not
// folded. +1 = Earn, −1 = Spend.
let draftSign = 1;

export const app = defineApp({
  name: "screentime",
  title: "Screen Time",
  glyph: "🎮",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  events: {
    // One bank entry. `minutes` is SIGNED — positive earned, negative spent —
    // validated in the reducer; malformed folds to a no-op. `by` is who logged
    // it (read from e.name, never set on emit).
    "screentime.entry": (s, e) => {
      const minutes = Number(e.minutes);
      if (!e.id || typeof e.kid !== "string" || !e.kid.trim() || !Number.isFinite(minutes) || minutes === 0) return s;
      return {
        items: addItem(s.items, {
          id: e.id,
          kid: e.kid.trim().slice(0, 40),
          minutes: Math.round(minutes),
          note: typeof e.note === "string" ? e.note.trim().slice(0, 120) : "",
          by: e.name || "",
          ts: e.ts || 0,
        }),
      };
    },
    "screentime.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/screen": {
      desc: "Bank screen time (negative minutes = spent)",
      args: "<kid> <minutes> <reason>",
      run: (a, ctx) => logEntry(a, ctx),
    },
  },
  composerPlaceholder: "Bank screen time…",

  // Companion: each entry reads as an action line in the Chat view.
  chatMessage(e) {
    if (e.type !== N.ev("entry")) return null;
    const minutes = Number(e.minutes);
    if (!e.kid || !Number.isFinite(minutes)) return null;
    const note = typeof e.note === "string" && e.note.trim() ? ` — ${e.note.trim()}` : "";
    return { text: `${e.kid} ${signedDur(minutes)}${note}`, action: true };
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.screentime-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.screentime-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.screentime-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.screentime-hero-txt { flex:1; min-width:0; }
.screentime-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.screentime-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.screentime-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.screentime-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.screentime-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.screentime-field::placeholder { color:var(--muted); }
.screentime-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.screentime-btn:hover { filter:brightness(1.05); }
.screentime-btn:active { transform:scale(.97); }
.screentime-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.screentime-btn.icon { min-width:44px; padding:0; font-size:18px; }
.screentime-btn:disabled { opacity:.45; cursor:default; }
.screentime-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.screentime-row { display:flex; align-items:center; gap:12px; }
.screentime-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.screentime-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.screentime-empty-glyph { font-size:44px; line-height:1; }
.screentime-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.screentime-empty-hint { font-size:13px; max-width:26ch; }
.screentime-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .screentime-app *, .screentime-app *::before, .screentime-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
/* Stat tiles — a wrapping row of remaining-time cards, big number over a label. */
.screentime-tiles { display:flex; flex-wrap:wrap; gap:10px; }
.screentime-tile { flex:1 1 130px; min-width:130px; display:flex; flex-direction:column; gap:4px; }
.screentime-tile-num { font-size:24px; font-weight:700; letter-spacing:-0.01em;
  font-variant-numeric:tabular-nums; line-height:1.1; }
.screentime-tile.warn .screentime-tile-num { color:var(--warn); }
.screentime-tile-label { font-size:12.5px; font-weight:600; color:var(--muted);
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.screentime-tile-state { margin-top:2px; }
.screentime-day { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.screentime-entry { display:flex; align-items:center; gap:11px; padding:4px 2px; }
.screentime-entry-body { flex:1; min-width:0; }
.screentime-entry-line { font-size:15px; overflow-wrap:anywhere; }
.screentime-entry-meta { font-size:11.5px; color:var(--muted); margin-top:1px; }
.screentime-amt { flex:0 0 auto; font-size:15px; font-weight:700; font-variant-numeric:tabular-nums; }
.screentime-amt.plus { color:var(--accent); }
.screentime-amt.minus { color:var(--muted); }
.screentime-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:16px;
  min-width:34px; min-height:34px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.screentime-x:hover { color:var(--danger); }
.screentime-toggle { display:flex; gap:6px; }
.screentime-seg { min-height:44px; min-width:44px; padding:0 12px; border:1px solid var(--border);
  border-radius:12px; background:var(--bg); color:var(--ink); font-size:14px; font-weight:650;
  cursor:var(--ui-cursor, pointer); transition:transform .12s ease; }
.screentime-seg[aria-pressed="true"] { background:var(--accent); color:var(--accent-ink); border-color:var(--accent); }
.screentime-seg:active { transform:scale(.96); }
.screentime-composer { display:flex; flex-direction:column; gap:8px; padding:10px 14px 0;
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.screentime-composer-row { display:flex; gap:8px; }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])];

    // Per-kid balances, in first-seen order.
    const balances = new Map();
    for (const it of items) balances.set(it.kid, (balances.get(it.kid) || 0) + it.minutes);
    const kids = [...balances.entries()];

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "screentime-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "screentime-hero";
    const hg = document.createElement("span"); hg.className = "screentime-hero-glyph"; hg.textContent = "🎮";
    const htxt = document.createElement("div"); htxt.className = "screentime-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "screentime-hero-title"; h1.textContent = "Screen Time";
    const sub = document.createElement("div"); sub.className = "screentime-hero-sub";
    sub.textContent = kids.length ? `${plural(kids.length, "kid", "kids")} banked` : "Bank the first minutes of screen time";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — stat tiles, then the ledger newest-first grouped by day.
    const scroll = document.createElement("div"); scroll.className = "screentime-scroll";

    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      const tiles = document.createElement("div"); tiles.className = "screentime-tiles";
      for (const [kid, bal] of kids) tiles.appendChild(balanceTile(kid, bal));
      scroll.appendChild(tiles);

      const ledger = [...items].sort((a, b) => b.ts - a.ts);
      let lastDay = null;
      for (const it of ledger) {
        const dk = dayKey(it.ts);
        if (dk !== lastDay) {
          lastDay = dk;
          const d = document.createElement("div"); d.className = "screentime-day"; d.textContent = dayLabel(it.ts);
          scroll.appendChild(d);
        }
        scroll.appendChild(entryRow(it, ctx));
      }
    }
    root.appendChild(scroll);

    // Composer: kid + minutes + reason, an Earn/Spend sign toggle, and Add.
    const composer = document.createElement("div"); composer.className = "screentime-composer";

    const topRow = document.createElement("div"); topRow.className = "screentime-composer-row";
    const kidInput = document.createElement("input"); kidInput.className = "screentime-field";
    kidInput.placeholder = "Kid"; kidInput.setAttribute("aria-label", "Kid's name"); kidInput.autocomplete = "off";
    kidInput.style.flex = "1 1 40%";
    const minInput = document.createElement("input"); minInput.className = "screentime-field";
    minInput.placeholder = "Minutes"; minInput.setAttribute("aria-label", "Minutes"); minInput.autocomplete = "off";
    minInput.inputMode = "numeric"; minInput.type = "text"; minInput.style.flex = "1 1 30%";
    topRow.append(kidInput, minInput);

    const bottomRow = document.createElement("div"); bottomRow.className = "screentime-composer-row";
    const reasonInput = document.createElement("input"); reasonInput.className = "screentime-field";
    reasonInput.placeholder = "Reason (optional)"; reasonInput.setAttribute("aria-label", "Reason"); reasonInput.autocomplete = "off";

    const toggle = document.createElement("div"); toggle.className = "screentime-toggle"; toggle.setAttribute("role", "group");
    toggle.setAttribute("aria-label", "Earn or spend");
    const earnBtn = document.createElement("button"); earnBtn.type = "button"; earnBtn.className = "screentime-seg"; earnBtn.textContent = "＋ Earn";
    const spendBtn = document.createElement("button"); spendBtn.type = "button"; spendBtn.className = "screentime-seg"; spendBtn.textContent = "− Spend";
    const paintToggle = () => {
      earnBtn.setAttribute("aria-pressed", draftSign > 0 ? "true" : "false");
      spendBtn.setAttribute("aria-pressed", draftSign < 0 ? "true" : "false");
    };
    earnBtn.onclick = () => { draftSign = 1; paintToggle(); minInput.focus(); };
    spendBtn.onclick = () => { draftSign = -1; paintToggle(); minInput.focus(); };
    paintToggle();
    toggle.append(earnBtn, spendBtn);

    // NO <form> submission: the sandbox has no allow-forms, so a real submit logs
    // "Blocked form submission" even when preventDefault'd. Only the primary Add
    // goes through submit(); the Earn/Spend segments keep their own onclick and
    // are already type="button". Enter on any text/number field submits.
    const submit = () => {
      const kid = kidInput.value.trim();
      const mag = Math.abs(Math.round(Number(minInput.value)));
      if (!kid || !Number.isFinite(mag) || mag === 0) { kidInput.focus(); return; }
      const minutes = mag * draftSign; // signed
      ctx.emit({ type: ctx.ev("entry"), id: ctx.id(), kid, minutes, note: reasonInput.value.trim() });
      minInput.value = ""; reasonInput.value = ""; kidInput.focus();
    };
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "screentime-btn"; addBtn.textContent = "Add";
    addBtn.onclick = submit;
    bottomRow.append(reasonInput, toggle, addBtn);

    const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
    kidInput.addEventListener("keydown", onEnter);
    minInput.addEventListener("keydown", onEnter);
    reasonInput.addEventListener("keydown", onEnter);

    const bar = document.createElement("div"); bar.className = "screentime-bar";
    bar.style.padding = "0"; bar.style.border = "none"; bar.style.background = "transparent";
    bar.append(bottomRow);

    composer.append(topRow, bar);
    root.appendChild(composer);
    el.appendChild(root);
  },
});

// A balance stat tile: kid name label under the remaining time. A balance ≤ 0
// gets a warn colour AND a "🚫 out" chip; under 15 min gets an "⏳ low" chip —
// so the state never reads by colour alone.
function balanceTile(kid, bal) {
  const out = bal <= 0, low = bal > 0 && bal < 15;
  const card = document.createElement("div");
  card.className = "screentime-card screentime-tile" + (out ? " warn" : "");
  const num = document.createElement("div"); num.className = "screentime-tile-num"; num.textContent = dur(bal);
  const label = document.createElement("div"); label.className = "screentime-tile-label"; label.textContent = kid;
  card.append(num, label);
  if (out || low) {
    const state = document.createElement("div"); state.className = "screentime-tile-state";
    const chip = document.createElement("span"); chip.className = "screentime-chip";
    chip.textContent = out ? "🚫 out" : "⏳ low";
    state.appendChild(chip); card.appendChild(state);
  }
  card.setAttribute("aria-label", `${kid}: ${dur(bal)} left${out ? " — out of time" : low ? " — running low" : ""}`);
  return card;
}

// One ledger line: kid · reason, its signed duration, and a remove button.
function entryRow(it, ctx) {
  const row = document.createElement("div"); row.className = "screentime-row screentime-entry";
  const body = document.createElement("div"); body.className = "screentime-entry-body";
  const line = document.createElement("div"); line.className = "screentime-entry-line";
  line.textContent = it.note ? `${it.kid} · ${it.note}` : it.kid;
  const meta = document.createElement("div"); meta.className = "screentime-entry-meta";
  const time = it.ts ? new Date(it.ts).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" }) : "";
  meta.textContent = [time, it.by].filter(Boolean).join(" · ");
  body.append(line, meta);
  const amt = document.createElement("div");
  amt.className = "screentime-amt " + (it.minutes < 0 ? "minus" : "plus");
  amt.textContent = signedDur(it.minutes);
  const x = document.createElement("button"); x.type = "button"; x.className = "screentime-x";
  x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.kid} ${signedDur(it.minutes)} entry`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(body, amt, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "screentime-empty";
  const g = document.createElement("div"); g.className = "screentime-empty-glyph"; g.textContent = "🎮";
  const t = document.createElement("div"); t.className = "screentime-empty-title"; t.textContent = "The bank is empty";
  const h = document.createElement("div"); h.className = "screentime-empty-hint";
  h.textContent = "Bank an earn or a spend below, or type /screen Leo 30 read a chapter from any chat.";
  e.append(g, t, h); return e;
}

// The command core: /screen <kid> <minutes> <reason>. Minutes may lead with a
// minus for time spent; anything after the number is the reason.
function logEntry(args, ctx) {
  const raw = (args || "").trim();
  if (!raw) return ctx.reply({ text: "Usage: /screen <kid> <minutes> <reason> — e.g. /screen Leo 30 read a chapter, or /screen Leo -20 played Roblox" });
  const parts = raw.split(/\s+/);
  const kid = parts.shift();
  const minutes = Math.round(Number(parts.shift()));
  if (!kid || !Number.isFinite(minutes) || minutes === 0) {
    return ctx.reply({ text: "Give a kid and a non-zero number of minutes — e.g. /screen Leo 30 read a chapter (use a leading − for time spent)." });
  }
  const note = parts.join(" ");
  ctx.emit({ type: ctx.ev("entry"), id: ctx.id(), kid, minutes, note });
  ctx.reply({ text: `Banked ${signedDur(minutes)} for ${kid}${note ? ` — ${note}` : ""}.`, short: `${kid} ${signedDur(minutes)}` });
}
