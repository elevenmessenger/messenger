// mealvote.js — "what's for dinner?" settled by the family. Anyone proposes a
// dinner ("tacos", "pasta bake"), everyone taps Vote, and the leader floats to
// the top with a 🏆. Add it to the family group and it reads as a companion: an
// Interface view (the ranked options) and a Chat view (each suggestion) folded
// from the one shared log.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, updateItem } from "../apps.js";

const N = namespace("mealvote");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const voteCount = (v) => (v && typeof v === "object" ? Object.keys(v).length : 0);

export const app = defineApp({
  name: "mealvote",
  title: "Dinner Vote",
  glyph: "🍽️",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are plain string literals so the static linter can see them;
  // handlers use ctx.ev(...) so the two never drift. Every key is prefixed with
  // the app name — hard rule 2.
  events: {
    // A dinner option. `by` is who suggested it (from e.name — never set on
    // emit). Starts with no votes.
    "mealvote.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 120), by: e.name || "Someone", ts: e.ts || 0, votes: {} }) }
        : s,
    // Toggle the sender's own vote. votes is a map uid→1; keyed by e.uid so each
    // member counts once. Never mutate — rebuild the map.
    "mealvote.vote": (s, e) => {
      if (!e.id || !e.uid) return s;
      const it = (s.items || []).find((i) => i.id === e.id);
      if (!it) return s;
      const votes = { ...(it.votes || {}) };
      if (votes[e.uid]) delete votes[e.uid];
      else votes[e.uid] = 1;
      return { items: updateItem(s.items, e.id, { votes }) };
    },
  },

  commands: {
    "/meal": { desc: "Suggest a dinner to vote on", args: "<option>", run: (a, ctx) => mealCmd(a, ctx) },
  },
  defaultCommand: "/meal",
  composerPlaceholder: "Suggest a dinner…",

  // Companion: a suggestion reads as an action line in chat; votes stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: `suggested ${e.text} for dinner`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.mealvote-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.mealvote-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.mealvote-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.mealvote-hero-txt { flex:1; min-width:0; }
.mealvote-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.mealvote-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.mealvote-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.mealvote-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.mealvote-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.mealvote-field::placeholder { color:var(--muted); }
.mealvote-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.mealvote-btn:hover { filter:brightness(1.05); }
.mealvote-btn:active { transform:scale(.97); }
.mealvote-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.mealvote-btn.icon { min-width:44px; padding:0; font-size:18px; }
.mealvote-btn:disabled { opacity:.45; cursor:default; }
.mealvote-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.mealvote-row { display:flex; align-items:center; gap:12px; }
.mealvote-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.mealvote-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.mealvote-empty-glyph { font-size:44px; line-height:1; }
.mealvote-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.mealvote-empty-hint { font-size:13px; max-width:26ch; }
.mealvote-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .mealvote-app *, .mealvote-app *::before, .mealvote-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.mealvote-opt { gap:10px; }
.mealvote-opt.leader { border-color:var(--accent); border-width:2px; padding:13px; }
.mealvote-main { flex:1; min-width:0; display:flex; flex-direction:column; gap:4px; }
.mealvote-text { font-size:15px; font-weight:600; overflow-wrap:anywhere; display:flex; align-items:center; gap:6px; }
.mealvote-meta { font-size:11.5px; color:var(--muted); }
.mealvote-tally { flex:0 0 auto; display:flex; flex-direction:column; align-items:center; gap:6px; }
.mealvote-count { font-size:20px; font-weight:750; font-variant-numeric:tabular-nums; line-height:1; }
.mealvote-count-label { font-size:10.5px; font-weight:650; letter-spacing:.03em; text-transform:uppercase; color:var(--muted); }
.mealvote-vote { min-height:40px; padding:6px 14px; border-radius:999px; border:1px solid var(--border);
  background:var(--bg); color:var(--ink); font-size:13px; font-weight:700; cursor:var(--ui-cursor, pointer);
  display:inline-flex; align-items:center; gap:6px; transition:transform .12s ease; white-space:nowrap; }
.mealvote-vote:active { transform:scale(.95); }
.mealvote-vote[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
`,

  render(state, el, ctx) {
    // Sort by vote count desc, then most-recent first for ties.
    const items = [...((state && state.items) || [])].sort(
      (a, b) => voteCount(b.votes) - voteCount(a.votes) || b.ts - a.ts,
    );
    const leader = items[0] && voteCount(items[0].votes) > 0 ? items[0] : null;

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "mealvote-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "mealvote-hero";
    const hg = document.createElement("span"); hg.className = "mealvote-hero-glyph"; hg.textContent = "🍽️";
    const htxt = document.createElement("div"); htxt.className = "mealvote-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "mealvote-hero-title"; h1.textContent = "Dinner Vote";
    const sub = document.createElement("div"); sub.className = "mealvote-hero-sub";
    sub.textContent = items.length
      ? (leader
        ? `${plural(items.length, "idea", "ideas")} · winning: ${leader.text}`
        : `${plural(items.length, "idea", "ideas")} · no votes yet`)
      : "Suggest what's for dinner below";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — ranked
    const scroll = document.createElement("div"); scroll.className = "mealvote-scroll";

    if (!items.length) {
      const e = document.createElement("div"); e.className = "mealvote-empty";
      const g = document.createElement("div"); g.className = "mealvote-empty-glyph"; g.textContent = "🍽️";
      const t = document.createElement("div"); t.className = "mealvote-empty-title"; t.textContent = "Nothing on the menu";
      const h = document.createElement("div"); h.className = "mealvote-empty-hint";
      h.textContent = "Suggest a dinner below, or type /meal tacos from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      for (const it of items) scroll.appendChild(optCard(it, it === leader, ctx));
    }
    root.appendChild(scroll);

    // Composer — NO <form> submission: the sandbox has no allow-forms, so a real
    // submit logs "Blocked form submission" even when preventDefault'd. Use a
    // plain container + type="button" + onclick, and wire Enter via keydown.
    const bar = document.createElement("div"); bar.className = "mealvote-bar";
    const input = document.createElement("input"); input.className = "mealvote-field";
    input.placeholder = "Suggest a dinner…"; input.setAttribute("aria-label", "Suggest a dinner option"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "mealvote-btn"; addBtn.textContent = "Add";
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

function optCard(it, isLeader, ctx) {
  const card = document.createElement("div");
  card.className = "mealvote-card mealvote-row mealvote-opt" + (isLeader ? " leader" : "");
  const main = document.createElement("div"); main.className = "mealvote-main";
  const text = document.createElement("div"); text.className = "mealvote-text";
  const name = document.createElement("span"); name.textContent = it.text;
  text.appendChild(name);
  if (isLeader) {
    const trophy = document.createElement("span"); trophy.className = "mealvote-chip";
    trophy.textContent = "🏆 Leading"; text.appendChild(trophy);
  }
  const meta = document.createElement("div"); meta.className = "mealvote-meta"; meta.textContent = `by ${it.by}`;
  main.append(text, meta);

  const tally = document.createElement("div"); tally.className = "mealvote-tally";
  const n = voteCount(it.votes);
  const count = document.createElement("div"); count.className = "mealvote-count"; count.textContent = n.toLocaleString();
  const clabel = document.createElement("div"); clabel.className = "mealvote-count-label"; clabel.textContent = n === 1 ? "vote" : "votes";
  const mine = !!(it.votes && ctx.me && it.votes[ctx.me]);
  const vote = document.createElement("button");
  vote.type = "button"; vote.className = "mealvote-vote";
  vote.setAttribute("aria-pressed", mine ? "true" : "false");
  vote.setAttribute("aria-label", mine ? `Remove your vote for ${it.text}` : `Vote for ${it.text}`);
  vote.textContent = mine ? "Voted ✓" : "Vote";
  vote.onclick = () => ctx.emit({ type: ctx.ev("vote"), id: it.id });
  tally.append(count, clabel, vote);

  card.append(main, tally);
  return card;
}

function mealCmd(args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: "Usage: /meal <option> — e.g. /meal homemade pizza" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
  ctx.reply({ text: `🍽️ Added “${text}” to the vote.`, short: `suggested ${text}` });
}
