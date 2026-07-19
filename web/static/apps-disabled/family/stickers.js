// stickers.js — a reward sticker board for the kids, working toward a goal.
// Add it to a chat (or keep it in your own) and it's ONE board folded from the
// thread's log: tap "＋ Add a star" to drop a ⭐ (with an optional "what for?"),
// fill the row toward the goal, and when it's reached, redeem the reward and
// start again. Companion shape: an earned star reads as an action line in the
// Chat view; the star grid renders in Interface.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("stickers");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const DEFAULT_GOAL = 10;

export const app = defineApp({
  name: "stickers",
  title: "Sticker Board",
  glyph: "⭐",
  places: ["you", "chat"],
  initialState: () => ({ stars: [], goal: DEFAULT_GOAL, reward: "" }),

  // Event keys are plain string literals (never computed) so the linter sees
  // them; render/commands use ctx.ev(...) so the two never drift.
  events: {
    // Earn a star. reason is optional; `by` is who earned it (from e.name).
    "stickers.add": (s, e) =>
      e.id
        ? { ...s, stars: addItem(s.stars, { id: e.id, reason: (typeof e.reason === "string" ? e.reason.trim().slice(0, 120) : ""), by: e.name || "", ts: e.ts || 0 }) }
        : s,
    "stickers.remove": (s, e) => ({ ...s, stars: removeItem(s.stars, e.id) }),
    // Redeem — clear the earned stars, keep the goal and reward for the next run.
    "stickers.redeem": (s) => ({ ...s, stars: [] }),
    // Settings: a positive goal (clamped 1–50) and an optional reward label.
    "stickers.config": (s, e) => {
      const goal = Math.max(1, Math.min(50, Math.round(Number(e.goal) || DEFAULT_GOAL)));
      const reward = typeof e.reward === "string" ? e.reward.trim().slice(0, 80) : s.reward;
      return { ...s, goal, reward };
    },
  },

  commands: {
    "/star": { desc: "Earn a star", args: "<what for?>", run: (a, ctx) => earnStar(a, ctx) },
  },
  defaultCommand: "/star",
  composerPlaceholder: "What earned a star?",

  // Companion: an earned star reads as an action line; other events stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("add")) {
      const why = typeof e.reason === "string" && e.reason.trim() ? ` ${e.reason.trim()}` : "";
      return { text: `earned a star ⭐${why}`, action: true };
    }
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.stickers-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.stickers-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.stickers-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.stickers-hero-txt { flex:1; min-width:0; }
.stickers-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.stickers-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.stickers-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.stickers-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.stickers-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.stickers-field::placeholder { color:var(--muted); }
.stickers-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.stickers-btn:hover { filter:brightness(1.05); }
.stickers-btn:active { transform:scale(.97); }
.stickers-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.stickers-btn.icon { min-width:44px; padding:0; font-size:18px; }
.stickers-btn:disabled { opacity:.45; cursor:default; }
.stickers-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.stickers-row { display:flex; align-items:center; gap:12px; }
.stickers-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.stickers-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.stickers-empty-glyph { font-size:44px; line-height:1; }
.stickers-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.stickers-empty-hint { font-size:13px; max-width:26ch; }
.stickers-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .stickers-app *, .stickers-app *::before, .stickers-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.stickers-grid { display:grid; grid-template-columns:repeat(auto-fit, minmax(34px, 1fr)); gap:8px;
  margin:2px 0 4px; }
.stickers-star { font-size:26px; line-height:1; text-align:center; transition:transform .15s ease; }
.stickers-star.on { animation:stickers-pop .2s ease; }
@keyframes stickers-pop { from { transform:scale(.4); opacity:.3; } to { transform:scale(1); opacity:1; } }
.stickers-progress { height:12px; border-radius:999px; background:var(--bubble-them); overflow:hidden; margin:6px 0 8px; }
.stickers-progress-fill { height:100%; border-radius:999px; background:var(--accent); transition:width .3s ease; }
.stickers-count { font-size:13px; font-weight:650; color:var(--muted); text-align:center;
  font-variant-numeric:tabular-nums; }
.stickers-celebrate { text-align:center; border-color:var(--accent);
  background:color-mix(in srgb, var(--accent) 14%, var(--panel)); display:flex; flex-direction:column; gap:10px; align-items:center; }
.stickers-celebrate-title { font-size:16px; font-weight:700; }
.stickers-celebrate-reward { font-size:14px; color:var(--muted); }
.stickers-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; }
.stickers-item { display:flex; align-items:center; gap:11px; padding:5px 2px; border-bottom:1px solid var(--border); }
.stickers-item:last-child { border-bottom:none; }
.stickers-item-glyph { font-size:20px; line-height:1; flex:0 0 auto; }
.stickers-item-body { flex:1; min-width:0; }
.stickers-item-reason { font-size:15px; overflow-wrap:anywhere; }
.stickers-item-meta { font-size:11.5px; color:var(--muted); margin-top:1px; }
.stickers-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.stickers-x:hover { color:var(--danger); }
.stickers-settings { display:flex; gap:8px; align-items:center; flex-wrap:wrap; }
.stickers-settings label { font-size:12px; font-weight:650; color:var(--muted); }
.stickers-settings .stickers-field { padding:9px 11px; font-size:14px; }
.stickers-goal-field { flex:0 0 74px; }
`,

  render(state, el, ctx) {
    const s = state || app.initialState();
    const goal = Math.max(1, s.goal || DEFAULT_GOAL);
    const stars = [...(s.stars || [])].sort((a, b) => (b.ts || 0) - (a.ts || 0));
    const count = stars.length;
    const reward = s.reward || "";
    const reached = count >= goal;

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "stickers-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "stickers-hero";
    const hg = document.createElement("span"); hg.className = "stickers-hero-glyph"; hg.textContent = "⭐";
    const htxt = document.createElement("div"); htxt.className = "stickers-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "stickers-hero-title"; h1.textContent = "Sticker Board";
    const sub = document.createElement("div"); sub.className = "stickers-hero-sub";
    sub.textContent = `${count.toLocaleString()} of ${goal.toLocaleString()} stars` + (reward ? ` · reward: ${reward}` : "");
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "stickers-scroll";

    // Progress card — the star grid, the bar, and the count.
    const prog = document.createElement("div"); prog.className = "stickers-card";
    const grid = document.createElement("div"); grid.className = "stickers-grid";
    grid.setAttribute("role", "img");
    grid.setAttribute("aria-label", `${count.toLocaleString()} of ${goal.toLocaleString()} stars earned`);
    for (let i = 0; i < goal; i++) {
      const star = document.createElement("span");
      star.className = "stickers-star" + (i < count ? " on" : "");
      star.textContent = i < count ? "⭐" : "☆";
      grid.appendChild(star);
    }
    prog.appendChild(grid);
    const bar = document.createElement("div"); bar.className = "stickers-progress";
    const fill = document.createElement("div"); fill.className = "stickers-progress-fill";
    fill.style.width = Math.min(100, (count / goal) * 100) + "%";
    bar.appendChild(fill); prog.appendChild(bar);
    const cnt = document.createElement("div"); cnt.className = "stickers-count";
    cnt.textContent = `${count.toLocaleString()} / ${goal.toLocaleString()} ${count === 1 ? "star" : "stars"}`;
    prog.appendChild(cnt);
    scroll.appendChild(prog);

    // Celebration when the goal is reached.
    if (reached) {
      const cel = document.createElement("div"); cel.className = "stickers-card stickers-celebrate";
      const ct = document.createElement("div"); ct.className = "stickers-celebrate-title"; ct.textContent = "🎉 Goal reached!";
      cel.appendChild(ct);
      if (reward) {
        const cr = document.createElement("div"); cr.className = "stickers-celebrate-reward"; cr.textContent = `Reward: ${reward}`;
        cel.appendChild(cr);
        const redeem = document.createElement("button"); redeem.type = "button"; redeem.className = "stickers-btn";
        redeem.textContent = "Redeem (reset)"; redeem.setAttribute("aria-label", "Redeem the reward and clear the board");
        redeem.onclick = () => ctx.emit({ type: ctx.ev("redeem") });
        cel.appendChild(redeem);
      }
      scroll.appendChild(cel);
    }

    // Recent stars list, with a per-star undo.
    if (!count) {
      const e = document.createElement("div"); e.className = "stickers-empty";
      const g = document.createElement("div"); g.className = "stickers-empty-glyph"; g.textContent = "⭐";
      const t = document.createElement("div"); t.className = "stickers-empty-title"; t.textContent = "No stars yet — earn the first one!";
      const h = document.createElement("div"); h.className = "stickers-empty-hint";
      h.textContent = "Tap ＋ Add a star below, or type /star tidied up from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      const sec = document.createElement("div"); sec.className = "stickers-section"; sec.textContent = "Recent stars";
      scroll.appendChild(sec);
      const list = document.createElement("div"); list.className = "stickers-card";
      for (const st of stars) {
        const item = document.createElement("div"); item.className = "stickers-item";
        const ig = document.createElement("span"); ig.className = "stickers-item-glyph"; ig.textContent = "⭐";
        const body = document.createElement("div"); body.className = "stickers-item-body";
        const reason = document.createElement("div"); reason.className = "stickers-item-reason";
        reason.textContent = st.reason || "A star";
        const meta = document.createElement("div"); meta.className = "stickers-item-meta";
        const who = st.by ? st.by : "";
        const when = st.ts ? new Date(st.ts).toLocaleDateString(undefined, { month: "short", day: "numeric" }) : "";
        meta.textContent = [who, when].filter(Boolean).join(" · ");
        body.append(reason, meta);
        const x = document.createElement("button"); x.type = "button"; x.className = "stickers-x";
        x.textContent = "×"; x.setAttribute("aria-label", `Remove this star${st.reason ? " (" + st.reason + ")" : ""}`);
        x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: st.id });
        item.append(ig, body, x);
        list.appendChild(item);
      }
      scroll.appendChild(list);
    }

    // Settings — goal + reward.
    const setSec = document.createElement("div"); setSec.className = "stickers-section"; setSec.textContent = "Goal & reward";
    scroll.appendChild(setSec);
    // NO <form> submission (sandbox has no allow-forms); plain container +
    // type="button" + Enter via keydown on each field.
    const setForm = document.createElement("div"); setForm.className = "stickers-card stickers-settings";
    const gl = document.createElement("label"); gl.textContent = "Goal"; gl.setAttribute("for", "stickers-goal");
    const goalInput = document.createElement("input"); goalInput.className = "stickers-field stickers-goal-field";
    goalInput.id = "stickers-goal"; goalInput.type = "number"; goalInput.min = "1"; goalInput.max = "50";
    goalInput.value = String(goal); goalInput.setAttribute("aria-label", "Stars needed to reach the goal");
    const rewardInput = document.createElement("input"); rewardInput.className = "stickers-field";
    rewardInput.placeholder = "Reward (e.g. ice cream)"; rewardInput.value = reward;
    rewardInput.setAttribute("aria-label", "Reward for reaching the goal"); rewardInput.autocomplete = "off";
    const saveBtn = document.createElement("button"); saveBtn.type = "button"; saveBtn.className = "stickers-btn ghost";
    saveBtn.textContent = "Save";
    const saveSettings = () => {
      ctx.emit({ type: ctx.ev("config"), goal: Number(goalInput.value) || DEFAULT_GOAL, reward: rewardInput.value.trim() });
    };
    saveBtn.onclick = saveSettings;
    const onSettingsEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); saveSettings(); } };
    goalInput.addEventListener("keydown", onSettingsEnter);
    rewardInput.addEventListener("keydown", onSettingsEnter);
    setForm.append(gl, goalInput, rewardInput, saveBtn);
    scroll.appendChild(setForm);
    root.appendChild(scroll);

    // Composer: the big primary "＋ Add a star" + an optional "what for?" field.
    // NO <form> submission (sandbox has no allow-forms); plain container +
    // type="button" + Enter via keydown.
    const form = document.createElement("div"); form.className = "stickers-bar";
    const input = document.createElement("input"); input.className = "stickers-field";
    input.placeholder = "What for? (optional)"; input.setAttribute("aria-label", "What earned the star"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "stickers-btn"; addBtn.style.flex = "0 0 auto";
    addBtn.textContent = "＋ Add a star";
    const submit = () => {
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), reason: input.value.trim() });
      input.value = ""; input.focus();
    };
    addBtn.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    form.append(input, addBtn);
    root.appendChild(form);
    el.appendChild(root);
  },
});

// /star <reason> — reason optional.
function earnStar(args, ctx) {
  const reason = (args || "").trim();
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), reason });
  ctx.reply({ text: reason ? `⭐ Star earned: ${reason}.` : "⭐ Star earned!", short: "earned a star" });
}
