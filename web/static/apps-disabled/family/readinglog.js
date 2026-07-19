// readinglog.js — a kids' reading log for the family. Log a book and how many
// minutes were read; three tiles up top keep score (total minutes, this week's
// minutes, and a day streak), and entries read newest-first, grouped by day.
// Add it to the family chat and every "20 min of The BFG" folds from the
// thread's encrypted log. Companion shape: /read 20 The BFG from any chat logs
// it, and each add narrates as an action line in the Chat view.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("readinglog");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Compact duration for large totals: 120 → "2h 0m", 45 → "45m".
function mins(m) {
  m = Math.max(0, Math.round(Number(m) || 0));
  const h = Math.floor(m / 60), mm = m % 60;
  return h ? `${h.toLocaleString()}h ${mm}m` : `${mm}m`;
}
// Local-day index so "same day" / streaks are timezone-correct.
function dayIndex(ts) { const d = new Date(ts); return Math.floor(new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime() / 86400000); }
const dayKey = (ts) => dayIndex(ts);
const dayLabel = (ts) => {
  const d = new Date(ts), t = new Date();
  const same = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (same(d, t)) return "Today";
  if (same(d, y)) return "Yesterday";
  return d.toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
};
// Monday-start week for "this week".
function weekStart(now) {
  const d = new Date(now); const dow = (d.getDay() + 6) % 7;
  return new Date(d.getFullYear(), d.getMonth(), d.getDate() - dow).getTime();
}

export const app = defineApp({
  name: "readinglog",
  title: "Reading log",
  glyph: "📚",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  events: {
    // book title + a positive minutes count; reader (by) + ts come from the
    // transport, never the emit.
    "readinglog.add": (s, e) => {
      const m = Math.round(Number(e.minutes));
      return e.id && typeof e.book === "string" && e.book.trim() && Number.isFinite(m) && m > 0
        ? { items: addItem(s.items, {
            id: e.id, book: e.book.trim().slice(0, 120), minutes: m, by: e.name || "", ts: e.ts || 0,
          }) }
        : s;
    },
    "readinglog.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/read": { desc: "Log a reading session", args: "<minutes> <book>", run: (a, ctx) => logRead(a, ctx) },
  },
  composerPlaceholder: "Log some reading…",

  chatMessage(e) {
    if (e.type !== N.ev("add")) return null;
    const m = Math.round(Number(e.minutes));
    if (!e.book || !Number.isFinite(m) || m <= 0) return null;
    return { text: `read ${m.toLocaleString()} min of ${String(e.book).trim()}`, action: true };
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.readinglog-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.readinglog-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.readinglog-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.readinglog-hero-txt { flex:1; min-width:0; }
.readinglog-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.readinglog-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.readinglog-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.readinglog-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.readinglog-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.readinglog-field::placeholder { color:var(--muted); }
.readinglog-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.readinglog-btn:hover { filter:brightness(1.05); }
.readinglog-btn:active { transform:scale(.97); }
.readinglog-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.readinglog-btn.icon { min-width:44px; padding:0; font-size:18px; }
.readinglog-btn:disabled { opacity:.45; cursor:default; }
.readinglog-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.readinglog-row { display:flex; align-items:center; gap:12px; }
.readinglog-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.readinglog-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.readinglog-empty-glyph { font-size:44px; line-height:1; }
.readinglog-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.readinglog-empty-hint { font-size:13px; max-width:26ch; }
.readinglog-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .readinglog-app *, .readinglog-app *::before, .readinglog-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.readinglog-tiles { display:flex; gap:10px; }
.readinglog-card.readinglog-tile { flex:1 1 0; min-width:0; padding:12px; text-align:center;
  display:flex; flex-direction:column; gap:2px; }
.readinglog-tile-num { font-size:22px; font-weight:750; letter-spacing:-0.02em;
  font-variant-numeric:tabular-nums; }
.readinglog-tile-label { font-size:11.5px; font-weight:600; color:var(--muted); }
.readinglog-day { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.readinglog-entry { display:flex; align-items:center; gap:12px; padding:5px 2px; }
.readinglog-entry-body { flex:1; min-width:0; }
.readinglog-entry-book { font-size:15px; overflow-wrap:anywhere; }
.readinglog-entry-by { font-size:11.5px; color:var(--muted); margin-top:1px; }
.readinglog-entry-mins { flex:0 0 auto; font-size:14px; font-weight:700; color:var(--accent);
  font-variant-numeric:tabular-nums; }
.readinglog-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.readinglog-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])].sort((a, b) => (b.ts || 0) - (a.ts || 0));
    const now = Date.now();
    const totalMins = items.reduce((s, i) => s + (Number(i.minutes) || 0), 0);
    const ws = weekStart(now);
    const weekMins = items.filter((i) => i.ts >= ws).reduce((s, i) => s + (Number(i.minutes) || 0), 0);
    // Day streak: consecutive days ending today that have at least one entry.
    const days = new Set(items.map((i) => dayIndex(i.ts)));
    let streak = 0;
    for (let d = dayIndex(now); days.has(d); d--) streak++;

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "readinglog-app";

    const hero = document.createElement("header"); hero.className = "readinglog-hero";
    const hg = document.createElement("span"); hg.className = "readinglog-hero-glyph"; hg.textContent = "📚";
    const htxt = document.createElement("div"); htxt.className = "readinglog-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "readinglog-hero-title"; h1.textContent = "Reading log";
    const sub = document.createElement("div"); sub.className = "readinglog-hero-sub";
    sub.textContent = items.length
      ? `${plural(items.length, "book", "books")} · ${mins(totalMins)} total`
      : "Log every reading session";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "readinglog-scroll";

    // Three stat tiles — shown even when empty (all zeros).
    const tiles = document.createElement("div"); tiles.className = "readinglog-tiles";
    tiles.appendChild(tile(mins(totalMins), "total"));
    tiles.appendChild(tile(mins(weekMins), "this week"));
    tiles.appendChild(tile(streak.toLocaleString(), "day streak")); // static label; the count is the tile number above it
    scroll.appendChild(tiles);

    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      let lastDay = null; let dayCard = null;
      for (const it of items) {
        const dk = dayKey(it.ts);
        if (dk !== lastDay) {
          lastDay = dk;
          const d = document.createElement("div"); d.className = "readinglog-day"; d.textContent = dayLabel(it.ts);
          scroll.appendChild(d);
          dayCard = document.createElement("div"); dayCard.className = "readinglog-card";
          scroll.appendChild(dayCard);
        }
        dayCard.appendChild(entryRow(it, ctx));
      }
    }
    root.appendChild(scroll);

    // Composer: book title + minutes. NO <form> submission: the sandbox has no
    // allow-forms, so a real submit logs "Blocked form submission" even when
    // preventDefault'd. Plain container + type="button" + onclick; Enter via
    // keydown on each field.
    const bar = document.createElement("div"); bar.className = "readinglog-bar";
    const book = document.createElement("input"); book.className = "readinglog-field";
    book.placeholder = "Book title"; book.setAttribute("aria-label", "Book title"); book.autocomplete = "off";
    const min = document.createElement("input"); min.className = "readinglog-field";
    min.type = "text"; min.inputMode = "numeric"; min.placeholder = "min"; min.style.flex = "0 0 26%";
    min.style.textAlign = "right"; min.setAttribute("aria-label", "Minutes read"); min.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "readinglog-btn"; addBtn.textContent = "Add";
    const submit = () => {
      const title = book.value.trim(); const m = Math.round(Number(min.value.trim()));
      if (!title || !Number.isFinite(m) || m <= 0) return;
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), book: title, minutes: m });
      book.value = ""; min.value = ""; book.focus();
    };
    addBtn.onclick = submit;
    const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
    book.addEventListener("keydown", onEnter);
    min.addEventListener("keydown", onEnter);
    bar.append(book, min, addBtn);
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function tile(num, label) {
  const c = document.createElement("div"); c.className = "readinglog-card readinglog-tile";
  const n = document.createElement("div"); n.className = "readinglog-tile-num"; n.textContent = num;
  const l = document.createElement("div"); l.className = "readinglog-tile-label"; l.textContent = label;
  c.append(n, l); return c;
}

function entryRow(it, ctx) {
  const row = document.createElement("div"); row.className = "readinglog-entry";
  const body = document.createElement("div"); body.className = "readinglog-entry-body";
  const bk = document.createElement("div"); bk.className = "readinglog-entry-book"; bk.textContent = it.book;
  const by = document.createElement("div"); by.className = "readinglog-entry-by";
  by.textContent = it.by ? "· " + it.by : "";
  body.append(bk, by);
  const m = document.createElement("div"); m.className = "readinglog-entry-mins";
  m.textContent = `${(Number(it.minutes) || 0).toLocaleString()} min`;
  const x = document.createElement("button");
  x.type = "button"; x.className = "readinglog-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.book}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(body, m, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "readinglog-empty";
  const g = document.createElement("div"); g.className = "readinglog-empty-glyph"; g.textContent = "📖";
  const t = document.createElement("div"); t.className = "readinglog-empty-title"; t.textContent = "No reading logged yet";
  const h = document.createElement("div"); h.className = "readinglog-empty-hint";
  h.textContent = "Add a book and minutes below, or type /read 20 The BFG from any chat.";
  e.append(g, t, h); return e;
}

// "/read <minutes> <book>" — the first token is the minutes, the rest the title.
function logRead(args, ctx) {
  const raw = (args || "").trim();
  const sp = raw.indexOf(" ");
  const m = Math.round(Number(sp === -1 ? raw : raw.slice(0, sp)));
  const book = sp === -1 ? "" : raw.slice(sp + 1).trim();
  if (!Number.isFinite(m) || m <= 0 || !book) return ctx.reply({ text: "Usage: /read <minutes> <book> — e.g. /read 20 The BFG" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), book, minutes: m });
  ctx.reply({ text: `Logged ${m.toLocaleString()} min of ${book}.`, short: `read ${m} min` });
}
