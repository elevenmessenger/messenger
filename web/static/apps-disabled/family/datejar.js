// datejar.js — the date-night idea jar for a couple. Drop ideas in ("mini golf",
// "cook something new"), then tap 🎡 Spin the jar and it pulls a random one you
// haven't done yet for tonight. Add it to your private two-person chat and it
// reads as a companion: an Interface view (the jar + tonight's pick) and a Chat
// view (each idea added, each spin) folded from the one shared log.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, updateItem, removeItem } from "../apps.js";

const N = namespace("datejar");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Pick a random not-done idea from a list; returns the chosen item or null.
// Called only in click/command handlers (never a reducer), and the RESULT id
// rides the emitted event so the fold stays deterministic — DESIGN.md / hard
// rule 7.
function spin(items) {
  const pool = (items || []).filter((i) => i && !i.done);
  if (!pool.length) return null;
  return pool[Math.floor(Math.random() * pool.length)];
}

export const app = defineApp({
  name: "datejar",
  title: "Date Jar",
  glyph: "💛",
  places: ["you", "chat"],
  initialState: () => ({ items: [], pick: null }),

  // Event keys are plain string literals (not computed `[N.ev()]`) so the static
  // linter can see them; render/handlers use ctx.ev(...) so the two never drift.
  // Every key is prefixed with the app name — hard rule 2.
  events: {
    // A fresh idea. `by` is who added it (read from the transport's e.name —
    // never set on emit).
    "datejar.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { ...s, items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 160), by: e.name || "", done: false, doneAt: 0 }) }
        : s,
    // Tonight's pick: the chosen id + when it was spun (e.ts, never Date.now()).
    // The idea's text also rides the event so the Chat projection can name it,
    // but the reducer keeps only {id, ts} — the text is looked up from items.
    "datejar.pick": (s, e) => (e.id ? { ...s, pick: { id: e.id, ts: e.ts || 0 } } : s),
    // Mark an idea done / not done.
    "datejar.did": (s, e) => {
      const it = (s.items || []).find((i) => i.id === e.id);
      if (!it) return s;
      return { ...s, items: updateItem(s.items, e.id, { done: !it.done, doneAt: it.done ? 0 : (e.ts || 0) }) };
    },
    "datejar.remove": (s, e) => ({ ...s, items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/date": { desc: "Drop a date-night idea in the jar", args: "<idea>", run: (a, ctx) => addIdea(a, ctx) },
    "/spin": { desc: "Pull a random idea for tonight", run: (a, ctx) => spinCmd(ctx) },
  },
  defaultCommand: "/date",
  composerPlaceholder: "Add a date-night idea…",

  // Companion: adds read as an action line; a spin reads as a bubble naming the
  // idea (the picked text rides the event so we needn't fold state here).
  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: "added a date idea 💛", action: true };
    if (e.type === N.ev("pick") && e.text) return { text: `🎡 Tonight: ${e.text}` };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.datejar-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.datejar-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.datejar-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.datejar-hero-txt { flex:1; min-width:0; }
.datejar-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.datejar-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.datejar-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.datejar-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.datejar-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.datejar-field::placeholder { color:var(--muted); }
.datejar-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.datejar-btn:hover { filter:brightness(1.05); }
.datejar-btn:active { transform:scale(.97); }
.datejar-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.datejar-btn.icon { min-width:44px; padding:0; font-size:18px; }
.datejar-btn:disabled { opacity:.45; cursor:default; }
.datejar-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.datejar-row { display:flex; align-items:center; gap:12px; }
.datejar-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.datejar-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.datejar-empty-glyph { font-size:44px; line-height:1; }
.datejar-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.datejar-empty-hint { font-size:13px; max-width:26ch; }
.datejar-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .datejar-app *, .datejar-app *::before, .datejar-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.datejar-tonight { background:var(--accent); color:var(--accent-ink); border:none;
  display:flex; flex-direction:column; gap:12px; align-items:flex-start; }
.datejar-tonight-label { font-size:11.5px; font-weight:700; letter-spacing:.06em; text-transform:uppercase;
  opacity:.85; display:flex; align-items:center; gap:6px; }
.datejar-tonight-text { font-size:20px; font-weight:700; line-height:1.25; overflow-wrap:anywhere; }
.datejar-spin { align-self:stretch; min-height:48px; border:none; border-radius:12px;
  background:var(--accent-ink); color:var(--accent); font-size:16px; font-weight:700;
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center; gap:8px;
  transition:transform .12s ease; }
.datejar-spin:active { transform:scale(.98); }
.datejar-spin:disabled { opacity:.5; cursor:default; }
.datejar-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; }
.datejar-idea { padding:6px 4px; border-bottom:1px solid var(--border); }
.datejar-did { flex:0 0 auto; min-width:auto; padding:6px 12px; min-height:34px; border-radius:999px;
  border:1px solid var(--border); background:var(--bg); color:var(--muted); font-size:12.5px; font-weight:650;
  cursor:var(--ui-cursor, pointer); white-space:nowrap; }
.datejar-did[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
.datejar-text { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.datejar-by { color:var(--muted); font-size:11.5px; margin-left:6px; }
.datejar-idea.done .datejar-text { color:var(--muted); }
.datejar-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.datejar-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const s = state || {};
    const items = [...(s.items || [])];
    const openCount = items.filter((i) => !i.done).length;
    const picked = s.pick && s.pick.id ? items.find((i) => i.id === s.pick.id) : null;

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "datejar-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "datejar-hero";
    const hg = document.createElement("span"); hg.className = "datejar-hero-glyph"; hg.textContent = "💛";
    const htxt = document.createElement("div"); htxt.className = "datejar-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "datejar-hero-title"; h1.textContent = "Date Jar";
    const sub = document.createElement("div"); sub.className = "datejar-hero-sub";
    sub.textContent = items.length
      ? `${plural(items.length, "date idea", "date ideas")} in the jar`
      : "Fill the jar with things to do together";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body
    const scroll = document.createElement("div"); scroll.className = "datejar-scroll";

    if (!items.length) {
      const e = document.createElement("div"); e.className = "datejar-empty";
      const g = document.createElement("div"); g.className = "datejar-empty-glyph"; g.textContent = "💛";
      const t = document.createElement("div"); t.className = "datejar-empty-title"; t.textContent = "The jar is empty";
      const h = document.createElement("div"); h.className = "datejar-empty-hint";
      h.textContent = "Add a date-night idea below, or type /date mini golf from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      // Tonight's pick card — prominent, with the spin button.
      const tonight = document.createElement("div"); tonight.className = "datejar-card datejar-tonight";
      const label = document.createElement("div"); label.className = "datejar-tonight-label";
      label.textContent = "Tonight's pick";
      const text = document.createElement("div"); text.className = "datejar-tonight-text";
      text.textContent = picked ? picked.text : "Spin the jar to choose your date";
      const spinBtn = document.createElement("button"); spinBtn.type = "button"; spinBtn.className = "datejar-spin";
      spinBtn.textContent = "🎡 Spin the jar";
      spinBtn.disabled = openCount === 0;
      spinBtn.setAttribute("aria-label", "Spin the jar for a random date idea");
      spinBtn.onclick = () => {
        const chosen = spin(ctx.getState() ? ctx.getState().items : items);
        if (chosen) ctx.emit({ type: ctx.ev("pick"), id: chosen.id, text: chosen.text });
      };
      tonight.append(label, text, spinBtn);
      scroll.appendChild(tonight);

      // The list of ideas.
      const sec = document.createElement("div"); sec.className = "datejar-section";
      sec.textContent = `Ideas · ${items.length.toLocaleString()}`;
      scroll.appendChild(sec);
      const list = document.createElement("div"); list.className = "datejar-card";
      for (const it of items) list.appendChild(ideaRow(it, ctx));
      scroll.appendChild(list);
    }
    root.appendChild(scroll);

    // Composer. NO <form> submission: the sandbox has no allow-forms, so a real
    // submit logs "Blocked form submission" even when preventDefault'd. Plain
    // container + type="button" + Enter keydown.
    const bar = document.createElement("div"); bar.className = "datejar-bar";
    const input = document.createElement("input"); input.className = "datejar-field";
    input.placeholder = "Add a date-night idea…"; input.setAttribute("aria-label", "Add a date-night idea"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "datejar-btn"; addBtn.textContent = "Add";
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

function ideaRow(it, ctx) {
  const row = document.createElement("div");
  row.className = "datejar-row datejar-idea" + (it.done ? " done" : "");
  const text = document.createElement("span"); text.className = "datejar-text"; text.textContent = it.text;
  if (it.by) { const by = document.createElement("span"); by.className = "datejar-by"; by.textContent = "· " + it.by; text.appendChild(by); }
  const did = document.createElement("button");
  did.type = "button"; did.className = "datejar-did";
  did.setAttribute("aria-pressed", it.done ? "true" : "false");
  did.setAttribute("aria-label", it.done ? `Mark “${it.text}” not done yet` : `Mark “${it.text}” as done`);
  did.textContent = it.done ? "did it ✓" : "did it";
  did.onclick = () => ctx.emit({ type: ctx.ev("did"), id: it.id });
  const x = document.createElement("button");
  x.type = "button"; x.className = "datejar-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove “${it.text}”`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(text, did, x);
  return row;
}

function addIdea(args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: "Usage: /date <idea> — e.g. /date sunset picnic" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
  ctx.reply({ text: `Dropped “${text}” in the jar 💛`, short: "added a date idea" });
}

function spinCmd(ctx) {
  const st = ctx.getState();
  const chosen = spin(st ? st.items : []);
  if (!chosen) return ctx.reply({ text: "Add some ideas first — try /date mini golf 💛" });
  ctx.emit({ type: ctx.ev("pick"), id: chosen.id, text: chosen.text });
  ctx.reply({ text: `🎡 Tonight: ${chosen.text}`, short: "spun the jar" });
}
