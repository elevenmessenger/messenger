// countdown.js — a shared countdown to the fun stuff: the holiday, the birthday,
// the last day of school. Add it to the family group and everyone folds the same
// list from the thread's encrypted log, so the number ticks down on every phone
// and the server only ever holds ciphertext. Companion shape: /countdown Disney
// on 2026-08-14 from any chat adds one; each add reads as an action line.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("countdown");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

const DAY = 86400000;
// Whole days from now to a target epoch (a local midnight). Ceiling so any moment
// during the target's own day reads as 0 → "Today", the day before as 1, etc.
// Computed in render from Date.now() (never in a fold).
const daysUntil = (date) => Math.ceil((date - Date.now()) / DAY);
// "YYYY-MM-DD" → epoch ms at LOCAL midnight (the handler's job; folds read it back).
const dateToEpoch = (ymd) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec((ymd || "").trim());
  if (!m) return 0;
  const d = new Date(Number(m[1]), Number(m[2]) - 1, Number(m[3]));
  return d.getTime();
};
const fmtDate = (date) =>
  new Date(date).toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric", year: "numeric" });

export const app = defineApp({
  name: "countdown",
  title: "Countdowns",
  glyph: "⏳",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // String-literal event keys so the static linter can see them; render/commands
  // use ctx.ev(...) so the two never drift.
  events: {
    // Add: a title and a target date (epoch ms at local midnight). `by` is read
    // from the transport's e.name — never set on emit.
    "countdown.add": (s, e) =>
      e.id && typeof e.title === "string" && e.title.trim() && Number.isFinite(e.date) && e.date > 0
        ? { items: addItem(s.items, { id: e.id, title: e.title.trim().slice(0, 80), date: e.date, by: e.name || "" }) }
        : s,
    "countdown.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/countdown": { desc: "Count down to a date", args: "<title> on <YYYY-MM-DD>", run: (a, ctx) => addCountdown(a, ctx) },
  },

  // Companion: each new countdown reads as an action line in the Chat view.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.title) return { text: `is counting down to “${e.title}”`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.countdown-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.countdown-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.countdown-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.countdown-hero-txt { flex:1; min-width:0; }
.countdown-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.countdown-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.countdown-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.countdown-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.countdown-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.countdown-field::placeholder { color:var(--muted); }
.countdown-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.countdown-btn:hover { filter:brightness(1.05); }
.countdown-btn:active { transform:scale(.97); }
.countdown-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.countdown-btn.icon { min-width:44px; padding:0; font-size:18px; }
.countdown-btn:disabled { opacity:.45; cursor:default; }
.countdown-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.countdown-row { display:flex; align-items:center; gap:12px; }
.countdown-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.countdown-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.countdown-empty-glyph { font-size:44px; line-height:1; }
.countdown-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.countdown-empty-hint { font-size:13px; max-width:26ch; }
.countdown-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .countdown-app *, .countdown-app *::before, .countdown-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.countdown-bar { flex-wrap:wrap; }
.countdown-date { flex:0 0 auto; padding:12px 12px; font-size:15px; border:1px solid var(--border);
  border-radius:12px; background:var(--bg); color:var(--ink); min-height:44px; }
.countdown-item { display:flex; align-items:center; gap:14px; }
.countdown-num { flex:0 0 auto; min-width:56px; text-align:center; }
.countdown-days { font-size:34px; font-weight:750; line-height:1; letter-spacing:-0.02em;
  font-variant-numeric:tabular-nums; }
.countdown-days-label { font-size:11px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin-top:3px; }
.countdown-body { flex:1; min-width:0; }
.countdown-name { font-size:16px; font-weight:650; overflow-wrap:anywhere; }
.countdown-when { font-size:12.5px; color:var(--muted); margin-top:2px; }
.countdown-item.today .countdown-days { font-size:22px; }
.countdown-item.past { opacity:.7; }
.countdown-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.countdown-x:hover { color:var(--danger); }
.countdown-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; }
`,

  render(state, el, ctx) {
    const items = (state && state.items) || [];
    // Derive days-left at draw time, then split upcoming vs. past.
    const withDays = items.map((it) => ({ ...it, left: daysUntil(it.date) }));
    const upcoming = withDays.filter((it) => it.left >= 0).sort((a, b) => a.left - b.left);
    const past = withDays.filter((it) => it.left < 0).sort((a, b) => b.date - a.date);
    const next = upcoming[0];

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "countdown-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "countdown-hero";
    const hg = document.createElement("span"); hg.className = "countdown-hero-glyph"; hg.textContent = "⏳";
    const htxt = document.createElement("div"); htxt.className = "countdown-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "countdown-hero-title"; h1.textContent = "Countdowns";
    const sub = document.createElement("div"); sub.className = "countdown-hero-sub";
    sub.textContent = next
      ? next.left === 0 ? `🎈 ${next.title} is today!` : `🎈 ${next.title} in ${plural(next.left, "day", "days")}`
      : "Add something to look forward to";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body
    const scroll = document.createElement("div"); scroll.className = "countdown-scroll";
    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      for (const it of upcoming) scroll.appendChild(card(it, ctx));
      if (past.length) {
        const sec = document.createElement("div"); sec.className = "countdown-section"; sec.textContent = "Been & gone";
        scroll.appendChild(sec);
        for (const it of past) scroll.appendChild(card(it, ctx));
      }
    }
    root.appendChild(scroll);

    // Composer — title + native date picker + Add. NO <form> submission: the
    // sandbox has no allow-forms, so a real submit logs "Blocked form submission"
    // even when preventDefault'd. Plain container + type="button" + Enter keydown.
    const bar = document.createElement("div"); bar.className = "countdown-bar";
    const title = document.createElement("input"); title.className = "countdown-field";
    title.placeholder = "What are you waiting for?"; title.setAttribute("aria-label", "Countdown title"); title.autocomplete = "off";
    const date = document.createElement("input"); date.className = "countdown-date"; date.type = "date";
    date.setAttribute("aria-label", "Date to count down to");
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "countdown-btn"; addBtn.textContent = "Add";
    const submit = () => {
      const t = title.value.trim();
      const epoch = dateToEpoch(date.value);
      if (!t || !epoch) return;
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), title: t, date: epoch });
      title.value = ""; date.value = ""; title.focus();
    };
    addBtn.onclick = submit;
    const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
    title.addEventListener("keydown", onEnter);
    date.addEventListener("keydown", onEnter);
    bar.append(title, date, addBtn);
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function card(it, ctx) {
  const wrap = document.createElement("div");
  wrap.className = "countdown-card countdown-item" + (it.left === 0 ? " today" : it.left < 0 ? " past" : "");

  const num = document.createElement("div"); num.className = "countdown-num";
  const big = document.createElement("div"); big.className = "countdown-days";
  const lbl = document.createElement("div"); lbl.className = "countdown-days-label";
  if (it.left === 0) { big.textContent = "🎉"; lbl.textContent = "Today!"; }
  else if (it.left < 0) { big.textContent = Math.abs(it.left).toLocaleString(); lbl.textContent = Math.abs(it.left) === 1 ? "day ago" : "days ago"; }
  else { big.textContent = it.left.toLocaleString(); lbl.textContent = it.left === 1 ? "day" : "days"; }
  num.append(big, lbl);

  const body = document.createElement("div"); body.className = "countdown-body";
  const name = document.createElement("div"); name.className = "countdown-name"; name.textContent = it.title;
  const when = document.createElement("div"); when.className = "countdown-when"; when.textContent = fmtDate(it.date);
  body.append(name, when);

  const x = document.createElement("button");
  x.type = "button"; x.className = "countdown-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.title}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });

  wrap.append(num, body, x);
  return wrap;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "countdown-empty";
  const g = document.createElement("div"); g.className = "countdown-empty-glyph"; g.textContent = "⏳";
  const t = document.createElement("div"); t.className = "countdown-empty-title"; t.textContent = "Nothing to count down to";
  const h = document.createElement("div"); h.className = "countdown-empty-hint";
  h.textContent = "Add a date below, or type /countdown holiday on 2026-08-14 from any chat.";
  e.append(g, t, h); return e;
}

// "/countdown <title> on <YYYY-MM-DD>" — split on the last " on " so titles may
// contain the word "on"; the date is the trailing token.
function addCountdown(args, ctx) {
  const raw = (args || "").trim();
  const m = /^(.*)\bon\s+(\d{4}-\d{2}-\d{2})\s*$/.exec(raw);
  if (!m || !m[1].trim()) {
    return ctx.reply({ text: "Usage: /countdown <title> on <YYYY-MM-DD> — e.g. /countdown last day of school on 2026-07-24" });
  }
  const title = m[1].trim();
  const epoch = dateToEpoch(m[2]);
  if (!epoch) return ctx.reply({ text: "That date didn't look right — use YYYY-MM-DD, e.g. 2026-08-14." });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), title, date: epoch });
  ctx.reply({ text: `Counting down to “${title}” on ${fmtDate(epoch)}.`, short: `counting down to ${title}` });
}
