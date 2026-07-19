// mealplan.js — the week's dinners on one card, folded from the thread's log.
// Add it to your couple chat or the family group: seven day cards, Mon→Sun, each
// holding one planned dinner. Tap a day to plan it; today's card is highlighted.
// Companion shape: setting a dinner reads as an action line in the Chat view; the
// week renders in Interface.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace } from "../apps.js";

const N = namespace("mealplan");

// The seven fixed day keys, in week order, with their display labels. JS
// getDay() is 0=Sun..6=Sat, so ORDER_BY_DOW maps a weekday index to its key.
const DAYS = [
  ["mon", "Monday"], ["tue", "Tuesday"], ["wed", "Wednesday"], ["thu", "Thursday"],
  ["fri", "Friday"], ["sat", "Saturday"], ["sun", "Sunday"],
];
const KEYS = DAYS.map(([k]) => k);
const LABEL = Object.fromEntries(DAYS);
const ORDER_BY_DOW = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];

// Normalise a user-typed day token ("monday" / "Mon" / "MON") to its key, or "".
const ALIASES = {
  mon: "mon", monday: "mon", tue: "tue", tues: "tue", tuesday: "tue",
  wed: "wed", weds: "wed", wednesday: "wed", thu: "thu", thur: "thu", thurs: "thu", thursday: "thu",
  fri: "fri", friday: "fri", sat: "sat", saturday: "sat", sun: "sun", sunday: "sun",
};
const normDay = (tok) => ALIASES[String(tok || "").trim().toLowerCase()] || "";

// A transient (module-level) "which day is being edited" flag — never state, so
// it never rides the fold; render reads it and clears it on save/clear.
let editing = null;

export const app = defineApp({
  name: "mealplan",
  title: "Meal Plan",
  glyph: "📅",
  places: ["you", "chat"],
  // Seven fixed keys, each an empty slot. Modelled as a keyed object, not a list.
  initialState: () => ({ days: Object.fromEntries(KEYS.map((k) => [k, { meal: "", by: "" }])) }),

  // Event keys are plain string literals (never computed) so the linter sees
  // them; render/commands use ctx.ev(...) so the two never drift.
  events: {
    // Set a day's dinner. Validate the day is one of the seven keys; a bad key or
    // empty meal folds to a no-op. `by` is who planned it (from e.name).
    "mealplan.set": (s, e) => {
      if (!KEYS.includes(e.day) || typeof e.meal !== "string" || !e.meal.trim()) return s;
      return { ...s, days: { ...s.days, [e.day]: { meal: e.meal.trim().slice(0, 120), by: e.name || "" } } };
    },
    "mealplan.clear": (s, e) => {
      if (!KEYS.includes(e.day)) return s;
      return { ...s, days: { ...s.days, [e.day]: { meal: "", by: "" } } };
    },
  },

  commands: {
    "/dinner": { desc: "Plan a dinner", args: "<day> <meal>", run: (a, ctx) => planDinner(a, ctx) },
  },
  defaultCommand: "/dinner",
  composerPlaceholder: "Plan a dinner, e.g. Fri tacos…",

  // Companion: planning a dinner reads as an action line; clears stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("set") && KEYS.includes(e.day) && typeof e.meal === "string" && e.meal.trim()) {
      return { text: `planned ${LABEL[e.day]}: ${e.meal.trim()}`, action: true };
    }
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.mealplan-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.mealplan-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.mealplan-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.mealplan-hero-txt { flex:1; min-width:0; }
.mealplan-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.mealplan-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.mealplan-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.mealplan-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.mealplan-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.mealplan-field::placeholder { color:var(--muted); }
.mealplan-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.mealplan-btn:hover { filter:brightness(1.05); }
.mealplan-btn:active { transform:scale(.97); }
.mealplan-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.mealplan-btn.icon { min-width:44px; padding:0; font-size:18px; }
.mealplan-btn:disabled { opacity:.45; cursor:default; }
.mealplan-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.mealplan-row { display:flex; align-items:center; gap:12px; }
.mealplan-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.mealplan-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.mealplan-empty-glyph { font-size:44px; line-height:1; }
.mealplan-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.mealplan-empty-hint { font-size:13px; max-width:26ch; }
.mealplan-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .mealplan-app *, .mealplan-app *::before, .mealplan-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.mealplan-day { display:flex; flex-direction:column; gap:8px; cursor:var(--ui-cursor, pointer); }
.mealplan-day.today { border-color:var(--accent); box-shadow:0 0 0 1px var(--accent), var(--shadow); }
.mealplan-day-head { display:flex; align-items:center; gap:8px; }
.mealplan-day-name { font-size:13px; font-weight:700; letter-spacing:.02em; }
.mealplan-today-chip { background:var(--accent); color:var(--accent-ink); }
.mealplan-day-meal { font-size:15px; overflow-wrap:anywhere; }
.mealplan-day-meal.empty { color:var(--muted); font-style:italic; }
.mealplan-day-by { color:var(--muted); font-size:11.5px; margin-left:6px; font-style:normal; }
.mealplan-edit { display:flex; gap:8px; align-items:center; flex-wrap:wrap; }
.mealplan-edit .mealplan-field { padding:9px 11px; font-size:14px; }
.mealplan-edit-btn { flex:0 0 auto; min-height:40px; padding:0 12px; font-size:14px; font-weight:650;
  border:none; border-radius:10px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); }
.mealplan-edit-btn.ghost { background:var(--bubble-them); color:var(--ink); }
`,

  render(state, el, ctx) {
    const s = state || app.initialState();
    const days = s.days || {};
    const planned = KEYS.filter((k) => days[k] && days[k].meal).length;
    const todayKey = ORDER_BY_DOW[new Date(Date.now()).getDay()]; // "today" from the clock — render only.

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "mealplan-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "mealplan-hero";
    const hg = document.createElement("span"); hg.className = "mealplan-hero-glyph"; hg.textContent = "📅";
    const htxt = document.createElement("div"); htxt.className = "mealplan-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "mealplan-hero-title"; h1.textContent = "Meal Plan";
    const sub = document.createElement("div"); sub.className = "mealplan-hero-sub";
    sub.textContent = planned
      ? `${planned.toLocaleString()} of 7 dinners planned`
      : "No dinners planned yet — tap a day to start";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "mealplan-scroll";

    for (const [key, name] of DAYS) {
      const slot = days[key] || { meal: "", by: "" };
      const isToday = key === todayKey;
      const card = document.createElement("div");
      card.className = "mealplan-card mealplan-day" + (isToday ? " today" : "");

      const head = document.createElement("div"); head.className = "mealplan-day-head";
      const nm = document.createElement("span"); nm.className = "mealplan-day-name"; nm.textContent = name;
      head.appendChild(nm);
      if (isToday) {
        const chip = document.createElement("span"); chip.className = "mealplan-chip mealplan-today-chip"; chip.textContent = "Today";
        head.appendChild(chip);
      }
      card.appendChild(head);

      if (editing === key) {
        // Inline edit row: an input pre-filled with the current meal + Save/Clear.
        const editRow = document.createElement("div"); editRow.className = "mealplan-edit";
        const input = document.createElement("input"); input.className = "mealplan-field";
        input.value = slot.meal || ""; input.placeholder = `${name} dinner…`;
        input.setAttribute("aria-label", `${name} dinner`); input.autocomplete = "off";
        const save = document.createElement("button"); save.type = "button"; save.className = "mealplan-edit-btn";
        save.textContent = "Save";
        const doSave = () => {
          const meal = input.value.trim();
          editing = null;
          if (meal) ctx.emit({ type: ctx.ev("set"), day: key, meal });
          else ctx.emit({ type: ctx.ev("clear"), day: key });
          app.render(ctx.getState(), el, ctx);
        };
        save.onclick = doSave;
        input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); doSave(); } });
        const clear = document.createElement("button"); clear.type = "button"; clear.className = "mealplan-edit-btn ghost";
        clear.textContent = "Clear"; clear.setAttribute("aria-label", `Clear ${name} dinner`);
        clear.onclick = () => {
          editing = null;
          ctx.emit({ type: ctx.ev("clear"), day: key });
          app.render(ctx.getState(), el, ctx);
        };
        editRow.append(input, save, clear);
        card.appendChild(editRow);
        // Focus the field so the keyboard is ready.
        setTimeout(() => input.focus(), 0);
      } else {
        const meal = document.createElement("div");
        meal.className = "mealplan-day-meal" + (slot.meal ? "" : " empty");
        meal.textContent = slot.meal || "Tap to plan";
        if (slot.meal && slot.by) {
          const by = document.createElement("span"); by.className = "mealplan-day-by"; by.textContent = "· " + slot.by;
          meal.appendChild(by);
        }
        card.appendChild(meal);
        card.setAttribute("role", "button"); card.tabIndex = 0;
        card.setAttribute("aria-label", slot.meal ? `Edit ${name} dinner: ${slot.meal}` : `Plan ${name} dinner`);
        const open = () => { editing = key; app.render(ctx.getState(), el, ctx); };
        card.onclick = open;
        card.onkeydown = (ev) => { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); open(); } };
      }
      scroll.appendChild(card);
    }
    root.appendChild(scroll);

    // Composer: quick-plan via "Fri tacos" — same grammar as /dinner. NO <form>
    // submission (sandbox has no allow-forms); plain container + type="button" +
    // Enter via keydown.
    const form = document.createElement("div"); form.className = "mealplan-bar";
    const input = document.createElement("input"); input.className = "mealplan-field";
    input.placeholder = "Plan a dinner, e.g. Fri tacos…"; input.setAttribute("aria-label", "Plan a dinner"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "mealplan-btn"; addBtn.textContent = "Plan";
    const submit = () => {
      const parsed = parsePlan(input.value);
      if (!parsed) { input.focus(); return; }
      ctx.emit({ type: ctx.ev("set"), day: parsed.day, meal: parsed.meal });
      input.value = ""; input.focus();
    };
    addBtn.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    form.append(input, addBtn);
    root.appendChild(form);
    el.appendChild(root);
  },
});

// Parse "Fri tacos" → { day:"fri", meal:"tacos" }; null if the first token isn't
// a day or there's no meal.
function parsePlan(raw) {
  const trimmed = (raw || "").trim();
  if (!trimmed) return null;
  const sp = trimmed.indexOf(" ");
  if (sp < 0) return null;
  const day = normDay(trimmed.slice(0, sp));
  const meal = trimmed.slice(sp + 1).trim();
  if (!day || !meal) return null;
  return { day, meal: meal.slice(0, 120) };
}

// /dinner <day> <meal>.
function planDinner(args, ctx) {
  const parsed = parsePlan(args);
  if (!parsed) return ctx.reply({ text: "Usage: /dinner <day> <meal> — e.g. /dinner Fri fish & chips" });
  ctx.emit({ type: ctx.ev("set"), day: parsed.day, meal: parsed.meal });
  ctx.reply({ text: `Planned ${LABEL[parsed.day]}: ${parsed.meal}.`, short: `planned ${LABEL[parsed.day].toLowerCase()}` });
}
