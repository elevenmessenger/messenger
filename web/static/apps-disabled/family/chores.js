// chores.js — the rotating chore rota: whose turn is it to walk the dog, take out
// the bins, load the dishwasher? Each chore keeps a list of people and a pointer
// to whoever's up; "Done — pass on" advances it. Add it to the family group and
// everyone folds the same rota from the thread's encrypted log, so a pass on one
// phone updates every phone and the server only ever holds ciphertext. Companion
// shape: adds and hand-offs read as action lines in the Chat view.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("chores");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Clean a people list: trim, drop empties, dedupe (case-insensitive), cap.
const cleanPeople = (arr) => {
  const seen = new Set();
  const out = [];
  for (const p of Array.isArray(arr) ? arr : []) {
    const name = String(p).trim();
    if (!name) continue;
    const key = name.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key); out.push(name);
    if (out.length >= 20) break;
  }
  return out;
};

export const app = defineApp({
  name: "chores",
  title: "Chore Rota",
  glyph: "🔁",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // String-literal event keys so the static linter can see them; render/commands
  // use ctx.ev(...) so the two never drift.
  events: {
    // Add a chore. Guard: a task and a NON-EMPTY people array (after cleaning) —
    // malformed events fold to a no-op. `by` is read from the transport's e.name.
    "chores.add": (s, e) => {
      const people = cleanPeople(e.people);
      return e.id && typeof e.task === "string" && e.task.trim() && people.length
        ? { items: addItem(s.items, { id: e.id, task: e.task.trim().slice(0, 120), people, turn: 0, by: e.name || "" }) }
        : s;
    },
    // Advance the turn to the next person; turn wraps safely and guards an empty
    // people array (which can't normally happen, but a fold must never throw).
    "chores.done": (s, e) => ({
      items: s.items.map((c) =>
        c.id === e.id && Array.isArray(c.people) && c.people.length
          ? { ...c, turn: (((c.turn || 0) + 1) % c.people.length) }
          : c),
    }),
    "chores.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/chore": { desc: "Add a chore on rotation", args: "<task>: <p1>, <p2>", run: (a, ctx) => addChore(a, ctx) },
  },

  // Companion: adds and hand-offs read as action lines. The done event carries
  // its own task + next-person for narration (display fields we own — never
  // name/ts/uid), computed from the sender's state at tap time.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.task) return { text: `added chore “${e.task}”`, action: true };
    if (e.type === N.ev("done") && e.task) return { text: `did “${e.task}” — next up ${e.next || "?"}`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.chores-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.chores-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.chores-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.chores-hero-txt { flex:1; min-width:0; }
.chores-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.chores-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.chores-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.chores-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.chores-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.chores-field::placeholder { color:var(--muted); }
.chores-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.chores-btn:hover { filter:brightness(1.05); }
.chores-btn:active { transform:scale(.97); }
.chores-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.chores-btn.icon { min-width:44px; padding:0; font-size:18px; }
.chores-btn:disabled { opacity:.45; cursor:default; }
.chores-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.chores-row { display:flex; align-items:center; gap:12px; }
.chores-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.chores-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.chores-empty-glyph { font-size:44px; line-height:1; }
.chores-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.chores-empty-hint { font-size:13px; max-width:26ch; }
.chores-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .chores-app *, .chores-app *::before, .chores-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.chores-bar { flex-wrap:wrap; }
.chores-item { display:flex; flex-direction:column; gap:10px; }
.chores-head { display:flex; align-items:flex-start; gap:12px; }
.chores-task { flex:1; min-width:0; font-size:16px; font-weight:650; overflow-wrap:anywhere; }
.chores-turn { font-size:14px; font-weight:600; }
.chores-turn b { color:var(--accent); }
.chores-controls { display:flex; align-items:center; gap:10px; flex-wrap:wrap; }
.chores-done { flex:0 0 auto; min-height:40px; padding:0 14px; font-size:14px; font-weight:650;
  border:none; border-radius:10px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); transition:transform .12s ease, filter .12s ease; }
.chores-done:hover { filter:brightness(1.05); }
.chores-done:active { transform:scale(.97); }
.chores-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); margin-left:auto; }
.chores-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const items = (state && state.items) || [];

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "chores-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "chores-hero";
    const hg = document.createElement("span"); hg.className = "chores-hero-glyph"; hg.textContent = "🔁";
    const htxt = document.createElement("div"); htxt.className = "chores-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "chores-hero-title"; h1.textContent = "Chore Rota";
    const sub = document.createElement("div"); sub.className = "chores-hero-sub";
    sub.textContent = items.length ? `${plural(items.length, "chore", "chores")} on rotation` : "Share the load, fair and square";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body
    const scroll = document.createElement("div"); scroll.className = "chores-scroll";
    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      for (const c of items) scroll.appendChild(choreCard(c, ctx));
    }
    root.appendChild(scroll);

    // Composer — task + people + Add. NO <form> submission (the sandbox has no
    // allow-forms — a real submit logs an error even when preventDefault'd).
    // Plain container + type="button" + onclick, Enter wired via keydown.
    const bar = document.createElement("div"); bar.className = "chores-bar";
    const task = document.createElement("input"); task.className = "chores-field";
    task.placeholder = "Chore (e.g. dishwasher)"; task.setAttribute("aria-label", "Chore name"); task.autocomplete = "off";
    const people = document.createElement("input"); people.className = "chores-field";
    people.placeholder = "comma, separated, names"; people.setAttribute("aria-label", "People on rotation, comma separated"); people.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "chores-btn"; addBtn.textContent = "Add";
    bar.append(task, people, addBtn);
    const submit = () => {
      const t = task.value.trim();
      const list = cleanPeople(people.value.split(","));
      if (!t || !list.length) return;
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), task: t, people: list });
      task.value = ""; people.value = ""; task.focus();
    };
    addBtn.onclick = submit;
    task.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    people.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function choreCard(c, ctx) {
  const people = Array.isArray(c.people) ? c.people : [];
  const turn = people.length ? (((c.turn || 0) % people.length) + people.length) % people.length : 0;
  const current = people[turn] || "—";
  const nextName = people.length ? people[(turn + 1) % people.length] : "—";

  const wrap = document.createElement("div"); wrap.className = "chores-card chores-item";

  const head = document.createElement("div"); head.className = "chores-head";
  const task = document.createElement("div"); task.className = "chores-task"; task.textContent = c.task;
  const x = document.createElement("button");
  x.type = "button"; x.className = "chores-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${c.task}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: c.id });
  head.append(task, x);

  const turnLine = document.createElement("div"); turnLine.className = "chores-turn";
  turnLine.append(document.createTextNode("👉 "));
  const who = document.createElement("b"); who.textContent = current;
  turnLine.append(who, document.createTextNode("'s turn"));

  const controls = document.createElement("div"); controls.className = "chores-controls";
  const done = document.createElement("button");
  done.type = "button"; done.className = "chores-done"; done.textContent = "Done — pass on";
  done.setAttribute("aria-label", `Mark ${c.task} done and pass to ${nextName}`);
  // Carry task + next person on the event for chat narration; the reducer still
  // computes the new turn itself, so these display fields can't corrupt the fold.
  done.onclick = () => ctx.emit({ type: ctx.ev("done"), id: c.id, task: c.task, next: nextName });
  const chip = document.createElement("span"); chip.className = "chores-chip";
  chip.textContent = `next up: ${nextName}`;
  controls.append(done, chip);

  wrap.append(head, turnLine, controls);
  return wrap;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "chores-empty";
  const g = document.createElement("div"); g.className = "chores-empty-glyph"; g.textContent = "🔁";
  const t = document.createElement("div"); t.className = "chores-empty-title"; t.textContent = "No chores on rotation";
  const h = document.createElement("div"); h.className = "chores-empty-hint";
  h.textContent = "Add a chore and the people who share it, or type /chore bins: Sam, Alex, Jo.";
  e.append(g, t, h); return e;
}

// "/chore <task>: <p1>, <p2>" — split on the first colon into task + people.
function addChore(args, ctx) {
  const raw = (args || "").trim();
  const idx = raw.indexOf(":");
  if (idx === -1) {
    return ctx.reply({ text: "Usage: /chore <task>: <p1>, <p2> — e.g. /chore dishwasher: Sam, Alex, Jo" });
  }
  const task = raw.slice(0, idx).trim();
  const people = cleanPeople(raw.slice(idx + 1).split(","));
  if (!task) return ctx.reply({ text: "That chore needs a name — e.g. /chore bins: Sam, Alex" });
  if (!people.length) return ctx.reply({ text: "Add at least one person — e.g. /chore bins: Sam, Alex" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), task, people });
  ctx.reply({ text: `Added “${task}” — ${people[0]} is up first.`, short: `added chore ${task}` });
}
