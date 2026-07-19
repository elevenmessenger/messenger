// whoswhere.js — the family "who's where / what's on" board. One shared, sorted
// timeline of everything coming up — Dad at football 4pm, Mia's dentist Tuesday,
// pizza Friday — so nobody has to ask. Add it to the family group (or keep it
// private): everyone folds the same encrypted log, so an entry on one phone
// shows on the others a moment later, and each entry ALSO books a server-side
// reminder (an encrypted notice) that nudges everyone when it's due. Takeover
// surface — the timeline IS the app, no Chat view.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("whoswhere");

const MIN = 60 * 1000, HOUR = 60 * MIN, DAY = 24 * HOUR;
const sameDay = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();

// A relative hint like "in 3h", "in 2 days", "just now", "2 days ago" — derived
// from the wall clock at render time (never in a fold).
const rel = (when, now) => {
  const diff = when - now, a = Math.abs(diff), ahead = diff >= 0;
  let n, unit;
  if (a < MIN) return "just now";
  if (a < HOUR) { n = Math.round(a / MIN); unit = n === 1 ? "min" : "mins"; }
  else if (a < DAY) { n = Math.round(a / HOUR); unit = n === 1 ? "hour" : "hours"; }
  else { n = Math.round(a / DAY); unit = n === 1 ? "day" : "days"; }
  return ahead ? `in ${n.toLocaleString()} ${unit}` : `${n.toLocaleString()} ${unit} ago`;
};

export const app = defineApp({
  name: "whoswhere",
  title: "Who's Where",
  glyph: "📍",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  events: {
    // One entry on the board. `when` is an absolute epoch-ms number; `sid` is the
    // server schedule id for its reminder (so any device can cancel it).
    // Validated in the reducer; malformed folds to a no-op. `by` is who added it.
    "whoswhere.add": (s, e) => {
      const when = Number(e.when);
      if (!e.id || typeof e.what !== "string" || !e.what.trim() || !Number.isFinite(when)) return s;
      return {
        items: addItem(s.items, {
          id: e.id,
          who: typeof e.who === "string" ? e.who.trim().slice(0, 40) : "",
          what: e.what.trim().slice(0, 80),
          where: typeof e.where === "string" ? e.where.trim().slice(0, 60) : "",
          when,
          by: e.name || "",
          sid: typeof e.sid === "string" ? e.sid : "",
        }),
      };
    },
    // The scheduled reminder lands here so it's a valid app event; it carries a
    // `notice` the transport already surfaced, so the fold itself is a no-op.
    "whoswhere.remind": (s) => s,
    "whoswhere.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.whoswhere-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.whoswhere-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.whoswhere-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.whoswhere-hero-txt { flex:1; min-width:0; }
.whoswhere-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.whoswhere-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.whoswhere-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.whoswhere-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.whoswhere-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.whoswhere-field::placeholder { color:var(--muted); }
.whoswhere-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.whoswhere-btn:hover { filter:brightness(1.05); }
.whoswhere-btn:active { transform:scale(.97); }
.whoswhere-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.whoswhere-btn.icon { min-width:44px; padding:0; font-size:18px; }
.whoswhere-btn:disabled { opacity:.45; cursor:default; }
.whoswhere-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.whoswhere-row { display:flex; align-items:center; gap:12px; }
.whoswhere-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.whoswhere-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.whoswhere-empty-glyph { font-size:44px; line-height:1; }
.whoswhere-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.whoswhere-empty-hint { font-size:13px; max-width:26ch; }
.whoswhere-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .whoswhere-app *, .whoswhere-app *::before, .whoswhere-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.whoswhere-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.whoswhere-entry { display:flex; align-items:flex-start; gap:12px; }
.whoswhere-entry.past { opacity:.6; }
.whoswhere-time { flex:0 0 auto; width:66px; font-size:13px; font-weight:700; font-variant-numeric:tabular-nums;
  color:var(--ink); line-height:1.3; }
.whoswhere-body { flex:1; min-width:0; display:flex; flex-direction:column; gap:4px; }
.whoswhere-what { font-size:15px; font-weight:600; overflow-wrap:anywhere; }
.whoswhere-who { color:var(--muted); font-weight:500; }
.whoswhere-meta { display:flex; flex-wrap:wrap; align-items:center; gap:6px; }
.whoswhere-rel { font-size:11.5px; color:var(--muted); font-variant-numeric:tabular-nums; }
.whoswhere-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:16px;
  min-width:34px; min-height:34px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.whoswhere-x:hover { color:var(--danger); }
.whoswhere-composer { display:flex; flex-direction:column; gap:8px; padding:10px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.whoswhere-composer-row { display:flex; gap:8px; }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])].sort((a, b) => a.when - b.when);
    const now = Date.now();
    const upcoming = items.filter((i) => i.when >= now);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "whoswhere-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "whoswhere-hero";
    const hg = document.createElement("span"); hg.className = "whoswhere-hero-glyph"; hg.textContent = "📍";
    const htxt = document.createElement("div"); htxt.className = "whoswhere-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "whoswhere-hero-title"; h1.textContent = "Who's Where";
    const sub = document.createElement("div"); sub.className = "whoswhere-hero-sub";
    // "1 coming up" / "4 coming up" — the count localises; the phrase is fixed.
    sub.textContent = upcoming.length ? `${upcoming.length.toLocaleString()} coming up` : "Nothing on the calendar yet";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — sections in time order, Past last and muted.
    const scroll = document.createElement("div"); scroll.className = "whoswhere-scroll";
    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      const today = new Date(now);
      const tomorrow = new Date(now); tomorrow.setDate(today.getDate() + 1);
      const bucket = (it) => {
        if (it.when < now) return "past";
        const d = new Date(it.when);
        if (sameDay(d, today)) return "today";
        if (sameDay(d, tomorrow)) return "tomorrow";
        return "later";
      };
      const groups = { today: [], tomorrow: [], later: [], past: [] };
      for (const it of items) groups[bucket(it)].push(it);
      const labels = { today: "Today", tomorrow: "Tomorrow", later: "Later", past: "Past" };
      for (const key of ["today", "tomorrow", "later", "past"]) {
        const list = groups[key];
        if (!list.length) continue;
        const head = document.createElement("div"); head.className = "whoswhere-section"; head.textContent = labels[key];
        scroll.appendChild(head);
        for (const it of list) scroll.appendChild(entryCard(it, now, key === "past", ctx));
      }
    }
    root.appendChild(scroll);

    // Composer — a small stacked layout: who / what, where, and a datetime. NO
    // <form> submission: the sandbox has no allow-forms, so a real submit logs
    // "Blocked form submission" even when preventDefault'd. Plain container +
    // type="button" + onclick; Enter on any text field submits.
    const composer = document.createElement("div"); composer.className = "whoswhere-composer";
    const row1 = document.createElement("div"); row1.className = "whoswhere-composer-row";
    const whoInput = document.createElement("input"); whoInput.className = "whoswhere-field";
    whoInput.placeholder = "Who"; whoInput.setAttribute("aria-label", "Who"); whoInput.autocomplete = "off"; whoInput.style.flex = "1 1 40%";
    const whatInput = document.createElement("input"); whatInput.className = "whoswhere-field";
    whatInput.placeholder = "What's on"; whatInput.setAttribute("aria-label", "What's on"); whatInput.autocomplete = "off";
    row1.append(whoInput, whatInput);

    const row2 = document.createElement("div"); row2.className = "whoswhere-composer-row";
    const whereInput = document.createElement("input"); whereInput.className = "whoswhere-field";
    whereInput.placeholder = "Where"; whereInput.setAttribute("aria-label", "Where"); whereInput.autocomplete = "off"; whereInput.style.flex = "1 1 40%";
    const whenInput = document.createElement("input"); whenInput.className = "whoswhere-field";
    whenInput.type = "datetime-local"; whenInput.setAttribute("aria-label", "When");
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "whoswhere-btn"; addBtn.textContent = "Add";
    row2.append(whereInput, whenInput, addBtn);

    composer.append(row1, row2);
    const submit = async () => {
      const what = whatInput.value.trim();
      const when = whenInput.value ? new Date(whenInput.value).getTime() : NaN;
      if (!what || !Number.isFinite(when)) { whatInput.focus(); return; }
      const who = whoInput.value.trim(), where = whereInput.value.trim();
      const id = ctx.id();
      // Book the reminder FIRST — its encrypted notice is what nudges every
      // device when it's due — then record the entry with the schedule id so any
      // device can cancel it. A failed schedule (offline) still records, sid-less.
      const sid = await ctx.schedule(
        { type: ctx.ev("remind"), id, notice: { title: `📍 ${what}`, body: [who, where].filter(Boolean).join(" · ") || "Coming up" } },
        when,
      );
      ctx.emit({ type: ctx.ev("add"), id, who, what, where, when, sid: sid || "" });
      whoInput.value = ""; whatInput.value = ""; whereInput.value = ""; whenInput.value = "";
      whoInput.focus();
    };
    addBtn.onclick = submit;
    const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
    whoInput.addEventListener("keydown", onEnter);
    whatInput.addEventListener("keydown", onEnter);
    whereInput.addEventListener("keydown", onEnter);
    root.appendChild(composer);
    el.appendChild(root);
  },
});

// One timeline row: the localized time, who · what, a where chip, and a relative
// hint. `past` mutes the row. Remove cancels the reminder, then drops the entry.
function entryCard(it, now, past, ctx) {
  const card = document.createElement("div");
  card.className = "whoswhere-card whoswhere-row whoswhere-entry" + (past ? " past" : "");
  const time = document.createElement("div"); time.className = "whoswhere-time";
  const d = new Date(it.when);
  time.textContent = d.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });

  const body = document.createElement("div"); body.className = "whoswhere-body";
  const what = document.createElement("div"); what.className = "whoswhere-what";
  what.textContent = it.what;
  if (it.who) { const who = document.createElement("span"); who.className = "whoswhere-who"; who.textContent = ` · ${it.who}`; what.appendChild(who); }
  const meta = document.createElement("div"); meta.className = "whoswhere-meta";
  if (it.where) { const chip = document.createElement("span"); chip.className = "whoswhere-chip"; chip.textContent = `📍 ${it.where}`; meta.appendChild(chip); }
  const r = document.createElement("span"); r.className = "whoswhere-rel"; r.textContent = rel(it.when, now); meta.appendChild(r);
  body.append(what, meta);

  const x = document.createElement("button"); x.type = "button"; x.className = "whoswhere-x";
  x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.what}`);
  x.onclick = () => {
    if (it.sid) ctx.unschedule(it.sid); // cancel the pending reminder
    ctx.emit({ type: ctx.ev("remove"), id: it.id });
  };
  card.append(time, body, x);
  return card;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "whoswhere-empty";
  const g = document.createElement("div"); g.className = "whoswhere-empty-glyph"; g.textContent = "📅";
  const t = document.createElement("div"); t.className = "whoswhere-empty-title"; t.textContent = "Nothing on the calendar";
  const h = document.createElement("div"); h.className = "whoswhere-empty-hint";
  h.textContent = "Add who's doing what and when below — everyone gets a reminder when it's due.";
  e.append(g, t, h); return e;
}
