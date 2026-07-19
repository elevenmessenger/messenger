// habits.js — a kids' habit tracker for the family. Add a habit ("brush teeth",
// "read 10 minutes"), tap the round check each day you do it, and watch a streak
// flame build. One shared list folded from the thread's encrypted log, so a tick
// on a kid's tablet shows on a parent's phone a moment later and the server only
// ever holds ciphertext. Companion shape: /habit <name> from any chat starts one,
// and each start/tick reads as an action line in the Chat view.
//
// This is the authoring guide's habit example reworked into the family design
// system — see DESIGN.md for the shared core every sibling embeds verbatim.
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("habit");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

const DAY = 86400000;
const dayOf = (ts) => Math.floor(ts / DAY);
// Current streak up to `today`: count back day-by-day while each is ticked.
const streakOf = (ticks, today) => {
  const set = new Set(ticks || []);
  let n = 0;
  for (let d = today; set.has(d); d--) n++;
  return n;
};

export const app = defineApp({
  name: "habit",
  title: "Habit Tracker",
  glyph: "🌱",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are plain string literals (not computed `[N.ev()]`) so the static
  // linter can see them; render/commands use ctx.ev(...) so the two never drift.
  events: {
    // Idempotent add: a fresh id, a name, an empty tick log.
    "habit.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 80), ticks: [] }) }
        : s,
    // Tick today: fold e.ts into a day number (never Date.now() in a fold — folds
    // replay). Add it only if absent, and cap the log to the last ~400 days so a
    // year-old habit doesn't grow without bound.
    "habit.tick": (s, e) => ({
      items: s.items.map((h) => {
        if (h.id !== e.id) return h;
        const d = dayOf(e.ts || 0);
        return h.ticks.includes(d) ? h : { ...h, ticks: [...h.ticks, d].slice(-400) };
      }),
    }),
    "habit.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/habit": { desc: "Start tracking a habit", args: "<name>", run: (a, ctx) => addHabit(a, ctx) },
  },
  defaultCommand: "/habit",
  composerPlaceholder: "Add a habit…",

  // Companion: starting a habit and each daily tick read as action lines.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: `started tracking “${e.text}”`, action: true };
    if (e.type === N.ev("tick")) return { text: `✓ done for today`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.habit-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.habit-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.habit-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.habit-hero-txt { flex:1; min-width:0; }
.habit-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.habit-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.habit-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.habit-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.habit-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.habit-field::placeholder { color:var(--muted); }
.habit-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.habit-btn:hover { filter:brightness(1.05); }
.habit-btn:active { transform:scale(.97); }
.habit-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.habit-btn.icon { min-width:44px; padding:0; font-size:18px; }
.habit-btn:disabled { opacity:.45; cursor:default; }
.habit-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.habit-row { display:flex; align-items:center; gap:12px; }
.habit-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.habit-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.habit-empty-glyph { font-size:44px; line-height:1; }
.habit-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.habit-empty-hint { font-size:13px; max-width:26ch; }
.habit-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .habit-app *, .habit-app *::before, .habit-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.habit-item { padding:6px 4px; border-bottom:1px solid var(--border); }
.habit-check { flex:0 0 auto; width:30px; height:30px; border-radius:999px; border:2px solid var(--border);
  background:var(--bg); display:grid; place-items:center; font-size:16px; cursor:var(--ui-cursor, pointer);
  transition:transform .15s ease, background .15s ease, border-color .15s ease; padding:0; }
.habit-check[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
.habit-check:active { transform:scale(.88); }
.habit-check:disabled { cursor:default; }
.habit-name { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.habit-streak { flex:0 0 auto; font-size:13px; font-weight:700; color:var(--warn);
  font-variant-numeric:tabular-nums; }
.habit-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.habit-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const items = (state && state.items) || [];
    const today = dayOf(Date.now());
    const best = items.reduce((m, h) => Math.max(m, streakOf(h.ticks, today)), 0);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "habit-app";

    // Hero — live subline: "4 habits · best streak 6🔥".
    const hero = document.createElement("header"); hero.className = "habit-hero";
    const hg = document.createElement("span"); hg.className = "habit-hero-glyph"; hg.textContent = "🌱";
    const htxt = document.createElement("div"); htxt.className = "habit-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "habit-hero-title"; h1.textContent = "Habit Tracker";
    const sub = document.createElement("div"); sub.className = "habit-hero-sub";
    sub.textContent = items.length
      ? `${plural(items.length, "habit", "habits")} · best streak ${best.toLocaleString()}🔥`
      : "Build a good habit, one day at a time";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body
    const scroll = document.createElement("div"); scroll.className = "habit-scroll";
    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      const list = document.createElement("div"); list.className = "habit-card";
      for (const h of items) list.appendChild(habitRow(h, today, ctx));
      scroll.appendChild(list);
    }
    root.appendChild(scroll);

    // Composer. NO <form> submission: the sandbox has no allow-forms, so a real
    // submit logs "Blocked form submission" even when preventDefault'd. Plain
    // container + type="button" + Enter keydown.
    const bar = document.createElement("div"); bar.className = "habit-bar";
    const input = document.createElement("input"); input.className = "habit-field";
    input.placeholder = "Add a habit…"; input.setAttribute("aria-label", "Add a habit"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "habit-btn";
    addBtn.textContent = "Add";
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

function habitRow(h, today, ctx) {
  const done = (h.ticks || []).includes(today);
  const streak = streakOf(h.ticks, today);
  const row = document.createElement("div"); row.className = "habit-row habit-item";

  const check = document.createElement("button");
  check.type = "button"; check.className = "habit-check";
  check.setAttribute("aria-pressed", done ? "true" : "false");
  check.setAttribute("aria-label", done ? `${h.text} — done today` : `Mark ${h.text} done today`);
  check.textContent = done ? "✓" : "";
  check.disabled = done; // idempotent add means a second tick today is a no-op
  check.onclick = () => ctx.emit({ type: ctx.ev("tick"), id: h.id });

  const name = document.createElement("span"); name.className = "habit-name"; name.textContent = h.text;

  const st = document.createElement("span"); st.className = "habit-streak";
  if (streak) { st.textContent = `${streak.toLocaleString()}🔥`; st.setAttribute("aria-label", `${plural(streak, "day", "days")} in a row`); }

  const x = document.createElement("button");
  x.type = "button"; x.className = "habit-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${h.text}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: h.id });

  row.append(check, name, st, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "habit-empty";
  const g = document.createElement("div"); g.className = "habit-empty-glyph"; g.textContent = "🌱";
  const t = document.createElement("div"); t.className = "habit-empty-title"; t.textContent = "No habits yet";
  const h = document.createElement("div"); h.className = "habit-empty-hint";
  h.textContent = "Add one below, or type /habit read for 10 minutes from any chat.";
  e.append(g, t, h); return e;
}

function addHabit(args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: "Usage: /habit <name> — e.g. /habit brush teeth" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
  ctx.reply({ text: `Tracking “${text}”. Tap the circle each day you do it.`, short: `tracking ${text}` });
}
