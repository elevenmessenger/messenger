// budget.js — a shared spending tracker for a couple or a family. Add it to
// your private chat and every "£12.40 lunch" folds into one running list from
// the thread's encrypted log — the server only ever holds ciphertext. A stat
// card up top shows what you've spent THIS calendar month; entries below read
// newest-first, grouped by day. Companion shape: /spent 12.40 lunch from any
// chat logs it, and each add narrates as an action line in the Chat view.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("budget");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
// Money helper: always two decimals, locale-grouped (£1,234.50).
const fmt = (n) => "£" + Number(n).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });

const sameMonth = (ts, ref) => {
  const a = new Date(ts), b = new Date(ref);
  return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth();
};
const dayKey = (ts) => { const d = new Date(ts); return `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`; };
const dayLabel = (ts) => {
  const d = new Date(ts), t = new Date();
  const same = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (same(d, t)) return "Today";
  if (same(d, y)) return "Yesterday";
  return d.toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
};

export const app = defineApp({
  name: "budget",
  title: "Budget",
  glyph: "💷",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  events: {
    // amount must be a positive, finite number; the note is optional. Data on
    // our own fields — `by`/ts come from the transport (e.name / e.ts).
    "budget.add": (s, e) => {
      const amount = Number(e.amount);
      return e.id && Number.isFinite(amount) && amount > 0
        ? { items: addItem(s.items, {
            id: e.id,
            amount: Math.round(amount * 100) / 100,
            note: (typeof e.note === "string" ? e.note.trim() : "").slice(0, 120),
            by: e.name || "", ts: e.ts || 0,
          }) }
        : s;
    },
    "budget.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/spent": { desc: "Log a spend", args: "<amount> <note>", run: (a, ctx) => logSpend(a, ctx) },
  },
  composerPlaceholder: "Log a spend…",

  // Companion: each add reads as an action line in the Chat view.
  chatMessage(e) {
    if (e.type !== N.ev("add")) return null;
    const amount = Number(e.amount);
    if (!Number.isFinite(amount) || amount <= 0) return null;
    const note = typeof e.note === "string" && e.note.trim() ? e.note.trim() : "something";
    return { text: `spent ${fmt(amount)} on ${note}`, action: true };
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.budget-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.budget-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.budget-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.budget-hero-txt { flex:1; min-width:0; }
.budget-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.budget-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.budget-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.budget-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.budget-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.budget-field::placeholder { color:var(--muted); }
.budget-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.budget-btn:hover { filter:brightness(1.05); }
.budget-btn:active { transform:scale(.97); }
.budget-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.budget-btn.icon { min-width:44px; padding:0; font-size:18px; }
.budget-btn:disabled { opacity:.45; cursor:default; }
.budget-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.budget-row { display:flex; align-items:center; gap:12px; }
.budget-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.budget-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.budget-empty-glyph { font-size:44px; line-height:1; }
.budget-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.budget-empty-hint { font-size:13px; max-width:26ch; }
.budget-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .budget-app *, .budget-app *::before, .budget-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.budget-stat { display:flex; align-items:baseline; gap:10px; }
.budget-stat-num { font-size:30px; font-weight:750; letter-spacing:-0.02em;
  font-variant-numeric:tabular-nums; }
.budget-stat-label { font-size:12.5px; font-weight:600; color:var(--muted); }
.budget-amt-input { flex:0 0 34%; text-align:right; font-variant-numeric:tabular-nums; }
.budget-day { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.budget-entry { display:flex; align-items:center; gap:12px; padding:5px 2px; }
.budget-entry-body { flex:1; min-width:0; }
.budget-entry-note { font-size:15px; overflow-wrap:anywhere; }
.budget-entry-by { font-size:11.5px; color:var(--muted); margin-top:1px; }
.budget-entry-amt { flex:0 0 auto; font-size:16px; font-weight:700; text-align:right;
  font-variant-numeric:tabular-nums; }
.budget-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.budget-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])].sort((a, b) => (b.ts || 0) - (a.ts || 0));
    const now = Date.now();
    const monthItems = items.filter((i) => sameMonth(i.ts, now));
    const monthTotal = monthItems.reduce((sum, i) => sum + (Number(i.amount) || 0), 0);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "budget-app";

    const hero = document.createElement("header"); hero.className = "budget-hero";
    const hg = document.createElement("span"); hg.className = "budget-hero-glyph"; hg.textContent = "💷";
    const htxt = document.createElement("div"); htxt.className = "budget-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "budget-hero-title"; h1.textContent = "Budget";
    const sub = document.createElement("div"); sub.className = "budget-hero-sub";
    sub.textContent = items.length
      ? `${fmt(monthTotal)} this month · ${plural(monthItems.length, "entry", "entries")}`
      : "Track what you spend together";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "budget-scroll";

    // Stat card — this month's total + count. Shown even when empty (£0.00).
    const stat = document.createElement("div"); stat.className = "budget-card budget-stat";
    const num = document.createElement("span"); num.className = "budget-stat-num"; num.textContent = fmt(monthTotal);
    const lbl = document.createElement("span"); lbl.className = "budget-stat-label";
    lbl.textContent = `this month · ${plural(monthItems.length, "entry", "entries")}`;
    stat.append(num, lbl); scroll.appendChild(stat);

    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      let lastDay = null; let dayCard = null;
      for (const it of items) {
        const dk = dayKey(it.ts);
        if (dk !== lastDay) {
          lastDay = dk;
          const d = document.createElement("div"); d.className = "budget-day"; d.textContent = dayLabel(it.ts);
          scroll.appendChild(d);
          dayCard = document.createElement("div"); dayCard.className = "budget-card";
          scroll.appendChild(dayCard);
        }
        dayCard.appendChild(entryRow(it, ctx));
      }
    }
    root.appendChild(scroll);

    // Composer: amount (decimal) + note. NO <form> submission — the sandbox has
    // no allow-forms, so a real submit logs an error even when preventDefault'd.
    // Plain container + type="button" + onclick, Enter wired via keydown.
    const bar = document.createElement("div"); bar.className = "budget-bar";
    const amt = document.createElement("input"); amt.className = "budget-field budget-amt-input";
    amt.type = "text"; amt.inputMode = "decimal"; amt.placeholder = "0.00";
    amt.setAttribute("aria-label", "Amount in pounds"); amt.autocomplete = "off";
    const note = document.createElement("input"); note.className = "budget-field";
    note.placeholder = "What for?"; note.setAttribute("aria-label", "What the spend was for"); note.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "budget-btn"; addBtn.textContent = "Add";
    bar.append(amt, note, addBtn);
    const submit = () => {
      const amount = Number(amt.value.trim().replace(/^£/, ""));
      if (!Number.isFinite(amount) || amount <= 0) { amt.focus(); return; }
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), amount, note: note.value.trim() });
      amt.value = ""; note.value = ""; amt.focus();
    };
    addBtn.onclick = submit;
    amt.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    note.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function entryRow(it, ctx) {
  const row = document.createElement("div"); row.className = "budget-entry";
  const body = document.createElement("div"); body.className = "budget-entry-body";
  const note = document.createElement("div"); note.className = "budget-entry-note";
  note.textContent = it.note || "—";
  const by = document.createElement("div"); by.className = "budget-entry-by";
  by.textContent = it.by ? "· by " + it.by : "";
  body.append(note, by);
  const amt = document.createElement("div"); amt.className = "budget-entry-amt"; amt.textContent = fmt(it.amount);
  const x = document.createElement("button");
  x.type = "button"; x.className = "budget-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${fmt(it.amount)} entry`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(body, amt, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "budget-empty";
  const g = document.createElement("div"); g.className = "budget-empty-glyph"; g.textContent = "💷";
  const t = document.createElement("div"); t.className = "budget-empty-title"; t.textContent = "No spending logged yet";
  const h = document.createElement("div"); h.className = "budget-empty-hint";
  h.textContent = "Add an amount and a note below, or type /spent 12.40 lunch from any chat.";
  e.append(g, t, h); return e;
}

// "/spent <amount> <note>" — the first token is the amount, the rest the note.
function logSpend(args, ctx) {
  const raw = (args || "").trim();
  const sp = raw.indexOf(" ");
  const amtStr = (sp === -1 ? raw : raw.slice(0, sp)).replace(/^£/, "");
  const note = sp === -1 ? "" : raw.slice(sp + 1).trim();
  const amount = Number(amtStr);
  if (!Number.isFinite(amount) || amount <= 0) return ctx.reply({ text: "Usage: /spent <amount> <note> — e.g. /spent 12.40 lunch" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), amount, note });
  ctx.reply({ text: `Logged ${fmt(amount)}${note ? " on " + note : ""}.`, short: `spent ${fmt(amount)}` });
}
