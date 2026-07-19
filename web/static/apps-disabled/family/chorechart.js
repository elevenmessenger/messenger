// chorechart.js — the family chore chart, folded from the thread's log. Add it
// to the family group and every kid sees the same board: a list of chores, each
// worth a few ⭐, and a big Done button. Tap it and you've claimed that chore for
// the day — the reducer lets each kid claim a given chore once per day, so a
// double-tap (or a re-fold of the log) never double-counts. A leaderboard at the
// top tallies this week's stars per kid. Companion shape: a claim reads as an
// action line in the Chat view; the board renders in Interface. The board is the
// same for everyone, but it's VIEWER-AWARE (DESIGN.md § Level 1): your own row is
// marked "(You)" and the hero speaks to your week — a render touch on shared
// state, not a secret.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("chorechart");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
// Day-number from an epoch ms — a TIMEZONE-INDEPENDENT bucket so the fold
// converges the same on every device (a local-timezone day would differ per
// phone and break replay). Reducers compute the day from e.ts with this; render
// derives "today" the same way from Date.now().
const dayNum = (ts) => Math.floor((ts || 0) / 86400000);
const WEEK_MS = 7 * 86400000;

export const app = defineApp({
  name: "chorechart",
  title: "Chore Chart",
  glyph: "🧹",
  places: ["you", "chat"],
  initialState: () => ({ tasks: [], done: [] }),

  // Event keys are plain string literals (never computed `[N.ev()]`) so the
  // static linter can see them; render/commands use ctx.ev(...) so the two never
  // drift. Every key is prefixed with the app name.
  events: {
    // Add a chore. points clamps to a sane 1–20; `by` is who added it (read from
    // the transport's e.name — never set on emit).
    "chorechart.addtask": (s, e) => {
      if (!e.id || typeof e.text !== "string" || !e.text.trim()) return s;
      const points = Math.max(1, Math.min(20, Math.round(Number(e.points) || 1)));
      return { ...s, tasks: addItem(s.tasks, { id: e.id, text: e.text.trim().slice(0, 120), points, by: e.name || "" }) };
    },
    "chorechart.removetask": (s, e) => ({ ...s, tasks: removeItem(s.tasks, e.id) }),
    // Claim a chore for the day. Idempotent by id, AND deduped per kid per day:
    // if this uid already claimed this taskId on the same day-number (computed
    // from e.ts, never Date.now()), fold to a no-op. text/points ride along so
    // the companion projection can name the chore without the board's state.
    "chorechart.claim": (s, e) => {
      if (!e.id || !e.taskId) return s;
      const day = dayNum(e.ts);
      const dup = (s.done || []).some((d) => d.taskId === e.taskId && d.uid === (e.uid || "") && dayNum(d.ts) === day);
      if (dup) return s;
      return { ...s, done: addItem(s.done, { id: e.id, taskId: e.taskId, kid: e.name || "", uid: e.uid || "", ts: e.ts || 0 }) };
    },
    // Undo today's claim — drop that done entry.
    "chorechart.unclaim": (s, e) => ({ ...s, done: removeItem(s.done, e.id) }),
  },

  commands: {
    "/chore": { desc: "Add a chore to the chart", args: "<chore>", run: (a, ctx) => addChore(a, ctx) },
  },
  defaultCommand: "/chore",
  composerPlaceholder: "Add a chore…",

  // Companion: a claim reads as an action line; adds/removes stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("claim") && e.text) {
      const pts = Math.max(1, Math.min(20, Math.round(Number(e.points) || 1)));
      return { text: `did “${e.text}” (+${pts.toLocaleString()}⭐)`, action: true };
    }
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.chorechart-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.chorechart-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.chorechart-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.chorechart-hero-txt { flex:1; min-width:0; }
.chorechart-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.chorechart-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.chorechart-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.chorechart-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.chorechart-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.chorechart-field::placeholder { color:var(--muted); }
.chorechart-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.chorechart-btn:hover { filter:brightness(1.05); }
.chorechart-btn:active { transform:scale(.97); }
.chorechart-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.chorechart-btn.icon { min-width:44px; padding:0; font-size:18px; }
.chorechart-btn:disabled { opacity:.45; cursor:default; }
.chorechart-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.chorechart-row { display:flex; align-items:center; gap:12px; }
.chorechart-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.chorechart-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.chorechart-empty-glyph { font-size:44px; line-height:1; }
.chorechart-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.chorechart-empty-hint { font-size:13px; max-width:26ch; }
.chorechart-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .chorechart-app *, .chorechart-app *::before, .chorechart-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.chorechart-board { display:flex; flex-direction:column; gap:8px; }
.chorechart-lead { display:flex; flex-direction:column; gap:6px; }
.chorechart-lead-title { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); }
.chorechart-lead-row { display:flex; align-items:center; gap:10px; padding:3px 2px; border-radius:8px; }
.chorechart-lead-row.you { background:color-mix(in srgb, var(--accent) 14%, transparent);
  padding:5px 8px; margin:0 -4px; }
.chorechart-lead-row.you .chorechart-lead-name { font-weight:700; }
.chorechart-lead-medal { font-size:20px; line-height:1; flex:0 0 auto; width:24px; text-align:center; }
.chorechart-lead-name { flex:1; min-width:0; font-size:15px; font-weight:600; overflow-wrap:anywhere; }
.chorechart-lead-stars { flex:0 0 auto; font-size:14px; font-weight:700; font-variant-numeric:tabular-nums; }
.chorechart-task { display:flex; align-items:center; gap:11px; padding:4px 2px; border-bottom:1px solid var(--border); }
.chorechart-task:last-child { border-bottom:none; }
.chorechart-task-body { flex:1; min-width:0; display:flex; flex-direction:column; gap:4px; }
.chorechart-task-text { font-size:15px; overflow-wrap:anywhere; }
.chorechart-task-by { color:var(--muted); font-size:11.5px; }
.chorechart-stars { align-self:flex-start; background:color-mix(in srgb, var(--warn) 22%, var(--panel));
  color:var(--ink); }
.chorechart-done { flex:0 0 auto; min-width:88px; min-height:44px; padding:0 14px; font-size:14px; font-weight:700;
  border:1px solid var(--accent); border-radius:12px; background:var(--bg); color:var(--accent);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center; gap:5px;
  transition:transform .12s ease, background .15s ease; }
.chorechart-done[aria-pressed="true"] { background:var(--accent); color:var(--accent-ink); }
.chorechart-done:active { transform:scale(.96); }
.chorechart-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.chorechart-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const s = state || app.initialState();
    const tasks = s.tasks || [];
    const done = s.done || [];
    const now = Date.now();
    const today = dayNum(now);
    const me = ctx.me || "";

    // This week's stars per kid — sum the claimed chore's points, grouped by
    // UID (so two kids who share a name don't merge, and we can mark the viewer's
    // own row); the name is just for display.
    const weekAgo = now - WEEK_MS;
    const byKid = new Map();
    for (const d of done) {
      if ((d.ts || 0) < weekAgo) continue;
      const task = tasks.find((t) => t.id === d.taskId);
      const pts = task ? task.points : 0;
      const key = d.uid || "n:" + (d.kid || "Someone");
      const cur = byKid.get(key) || { uid: d.uid || "", name: d.kid || "Someone", stars: 0 };
      cur.stars += pts;
      byKid.set(key, cur);
    }
    const board = [...byKid.values()].sort((a, b) => b.stars - a.stars);
    const leader = board[0];
    const mine = board.find((r) => r.uid && r.uid === me); // the viewer's own row

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "chorechart-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "chorechart-hero";
    const hg = document.createElement("span"); hg.className = "chorechart-hero-glyph"; hg.textContent = "🧹";
    const htxt = document.createElement("div"); htxt.className = "chorechart-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "chorechart-hero-title"; h1.textContent = "Chore Chart";
    const sub = document.createElement("div"); sub.className = "chorechart-hero-sub";
    // Viewer-aware subline (DESIGN.md § Level 1): everyone sees the same board,
    // but the hero speaks to YOU — your own weekly stars when you have them.
    if (!tasks.length) sub.textContent = "Add the first chore to get started";
    else if (mine && leader && mine !== leader) sub.textContent = `You: ${mine.stars.toLocaleString()}⭐ · leader ${leader.name} (${leader.stars.toLocaleString()}⭐)`;
    else if (mine) sub.textContent = `You're in the lead — ${mine.stars.toLocaleString()}⭐ this week 🎉`;
    else if (leader) sub.textContent = `${plural(tasks.length, "chore", "chores")} · leader ${leader.name} (${leader.stars.toLocaleString()}⭐)`;
    else sub.textContent = `${plural(tasks.length, "chore", "chores")} · no stars yet this week`;
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "chorechart-scroll";

    if (!tasks.length) {
      const e = document.createElement("div"); e.className = "chorechart-empty";
      const g = document.createElement("div"); g.className = "chorechart-empty-glyph"; g.textContent = "🧹";
      const t = document.createElement("div"); t.className = "chorechart-empty-title"; t.textContent = "No chores yet";
      const h = document.createElement("div"); h.className = "chorechart-empty-hint";
      h.textContent = "Add a chore below, or type /chore make the bed from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      // Leaderboard card — this week's stars per kid, top three medalled.
      if (board.length) {
        const lead = document.createElement("div"); lead.className = "chorechart-card chorechart-lead";
        const lt = document.createElement("div"); lt.className = "chorechart-lead-title"; lt.textContent = "This week's stars";
        lead.appendChild(lt);
        const MEDALS = ["🥇", "🥈", "🥉"];
        board.forEach((row, i) => {
          const you = row.uid && row.uid === me;
          const r = document.createElement("div"); r.className = "chorechart-lead-row" + (you ? " you" : "");
          const medal = document.createElement("span"); medal.className = "chorechart-lead-medal";
          medal.textContent = MEDALS[i] || "·";
          if (MEDALS[i]) medal.setAttribute("aria-label", `Rank ${i + 1}`);
          const nm = document.createElement("span"); nm.className = "chorechart-lead-name";
          nm.textContent = you ? `${row.name} (You)` : row.name;
          const st = document.createElement("span"); st.className = "chorechart-lead-stars";
          st.textContent = `${row.stars.toLocaleString()}⭐`;
          r.append(medal, nm, st); lead.appendChild(r);
        });
        scroll.appendChild(lead);
      }

      // Task list.
      const list = document.createElement("div"); list.className = "chorechart-card chorechart-board";
      for (const t of tasks) {
        // Did the current viewer already claim this chore today?
        const mine = done.find((d) => d.taskId === t.id && d.uid === me && dayNum(d.ts) === today);
        const row = document.createElement("div"); row.className = "chorechart-task";

        const body = document.createElement("div"); body.className = "chorechart-task-body";
        const text = document.createElement("div"); text.className = "chorechart-task-text"; text.textContent = t.text;
        if (t.by) { const by = document.createElement("span"); by.className = "chorechart-task-by"; by.textContent = "· " + t.by; text.appendChild(by); }
        const stars = document.createElement("span"); stars.className = "chorechart-chip chorechart-stars";
        stars.textContent = `⭐×${t.points.toLocaleString()}`;
        stars.setAttribute("aria-label", plural(t.points, "star", "stars"));
        body.append(text, stars);

        const doneBtn = document.createElement("button"); doneBtn.type = "button"; doneBtn.className = "chorechart-done";
        doneBtn.setAttribute("aria-pressed", mine ? "true" : "false");
        doneBtn.textContent = mine ? "✓ Done" : "Done";
        doneBtn.setAttribute("aria-label", mine ? `Undo today's claim of ${t.text}` : `Mark ${t.text} done`);
        doneBtn.onclick = () => {
          if (mine) ctx.emit({ type: ctx.ev("unclaim"), id: mine.id });
          else ctx.emit({ type: ctx.ev("claim"), id: ctx.id(), taskId: t.id, text: t.text, points: t.points });
        };

        const x = document.createElement("button"); x.type = "button"; x.className = "chorechart-x";
        x.textContent = "×"; x.setAttribute("aria-label", `Remove ${t.text}`);
        x.onclick = () => ctx.emit({ type: ctx.ev("removetask"), id: t.id });

        row.append(body, doneBtn, x);
        list.appendChild(row);
      }
      scroll.appendChild(list);
    }
    root.appendChild(scroll);

    // Composer: a chore text field + a points number field + Add. NO <form>
    // submission (the sandbox has no allow-forms — a real submit logs an error
    // even when preventDefault'd). Plain container + type="button" + onclick,
    // Enter wired via keydown.
    const bar = document.createElement("div"); bar.className = "chorechart-bar";
    const input = document.createElement("input"); input.className = "chorechart-field";
    input.placeholder = "Add a chore…"; input.setAttribute("aria-label", "Chore name"); input.autocomplete = "off";
    const pts = document.createElement("input"); pts.className = "chorechart-field"; pts.type = "number";
    pts.min = "1"; pts.max = "20"; pts.value = "1"; pts.style.flex = "0 0 68px";
    pts.setAttribute("aria-label", "Stars for this chore");
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "chorechart-btn"; addBtn.textContent = "Add";
    bar.append(input, pts, addBtn);
    const submit = () => {
      const text = input.value.trim();
      if (!text) return;
      const points = Math.max(1, Math.min(20, Math.round(Number(pts.value) || 1)));
      ctx.emit({ type: ctx.ev("addtask"), id: ctx.id(), text, points });
      input.value = ""; pts.value = "1"; input.focus();
    };
    addBtn.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    pts.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    root.appendChild(bar);
    el.appendChild(root);
  },
});

// /chore <task> — first optional trailing number is the point value, else 1.
function addChore(args, ctx) {
  const raw = (args || "").trim();
  if (!raw) return ctx.reply({ text: "Usage: /chore <chore> — e.g. /chore take out the bins" });
  let text = raw, points = 1;
  const m = raw.match(/\s+(\d{1,2})\s*$/); // a trailing "…tidy room 3"
  if (m) { points = Math.max(1, Math.min(20, Number(m[1]))); text = raw.slice(0, m.index).trim() || raw; }
  ctx.emit({ type: ctx.ev("addtask"), id: ctx.id(), text: text.slice(0, 120), points });
  ctx.reply({ text: `Added “${text}” (${points}⭐).`, short: `added a chore` });
}
