// tictactoe.js — a shared game of noughts & crosses for the family group. Add
// it to a chat and it's ONE board everyone folds from the thread's log, so two
// people on two phones play the same game in real time. Marks bind to whoever
// moves first (❌) and second (⭕); the reducer enforces turns, so nobody can
// play for the other. Takeover surface (no Chat view) — the board IS the app.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp } from "../apps.js";

const LINES = [[0,1,2],[3,4,5],[6,7,8],[0,3,6],[1,4,7],[2,5,8],[0,4,8],[2,4,6]];
const winnerOf = (c) => {
  for (const [a, b, d] of LINES) if (c[a] && c[a] === c[b] && c[a] === c[d]) return { mark: c[a], line: [a, b, d] };
  return null;
};
const MARK = { x: "❌", o: "⭕" };

export const app = defineApp({
  name: "tictactoe",
  title: "Tic-Tac-Toe",
  glyph: "⭕",
  places: ["you", "chat"],
  initialState: () => ({ cells: ["", "", "", "", "", "", "", "", ""], next: "x", x: null, o: null, wins: { x: 0, o: 0, draw: 0 }, done: false }),

  events: {
    // A tap on cell i. The mover binds to ❌ (first) or ⭕ (second); after that
    // only the player whose turn it is may move. Idempotent: a filled cell or a
    // finished board folds to a no-op, so replaying the log is safe.
    "tictactoe.move": (s, e) => {
      if (s.done) return s;
      const i = e.i;
      if (!Number.isInteger(i) || i < 0 || i > 8 || s.cells[i]) return s;
      let x = s.x, o = s.o, mark;
      if (!x) { x = { uid: e.uid || "", name: e.name || "Player 1" }; mark = "x"; }
      else if (!o && e.uid !== x.uid) { o = { uid: e.uid || "", name: e.name || "Player 2" }; mark = "o"; }
      else {
        mark = s.next;
        const who = mark === "x" ? x : o;
        if (!who || e.uid !== who.uid) return s; // not this player's turn
      }
      if (mark !== s.next) return s; // binding must match the turn
      const cells = s.cells.slice();
      cells[i] = mark;
      const win = winnerOf(cells);
      const full = cells.every(Boolean);
      const wins = { ...s.wins };
      let done = false;
      if (win) { wins[win.mark]++; done = true; }
      else if (full) { wins.draw++; done = true; }
      return { ...s, cells, x, o, next: mark === "x" ? "o" : "x", wins, done };
    },
    // Next round — keep the two players and the running score, clear the board.
    "tictactoe.reset": (s) => ({ ...s, cells: ["", "", "", "", "", "", "", "", ""], next: "x", done: false }),
    // Fresh match — release the player bindings so a new pair can start.
    "tictactoe.newgame": (s) => ({ cells: ["", "", "", "", "", "", "", "", ""], next: "x", x: null, o: null, wins: { x: 0, o: 0, draw: 0 }, done: false }),
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.tictactoe-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.tictactoe-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.tictactoe-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.tictactoe-hero-txt { flex:1; min-width:0; }
.tictactoe-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.tictactoe-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.tictactoe-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.tictactoe-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.tictactoe-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.tictactoe-field::placeholder { color:var(--muted); }
.tictactoe-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.tictactoe-btn:hover { filter:brightness(1.05); }
.tictactoe-btn:active { transform:scale(.97); }
.tictactoe-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.tictactoe-btn.icon { min-width:44px; padding:0; font-size:18px; }
.tictactoe-btn:disabled { opacity:.45; cursor:default; }
.tictactoe-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.tictactoe-row { display:flex; align-items:center; gap:12px; }
.tictactoe-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.tictactoe-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.tictactoe-empty-glyph { font-size:44px; line-height:1; }
.tictactoe-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.tictactoe-empty-hint { font-size:13px; max-width:26ch; }
.tictactoe-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .tictactoe-app *, .tictactoe-app *::before, .tictactoe-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.tictactoe-status { text-align:center; font-size:16px; font-weight:650; padding:4px 0 2px; }
.tictactoe-scores { display:flex; gap:8px; justify-content:center; }
.tictactoe-board { display:grid; grid-template-columns:repeat(3, 1fr); gap:10px;
  width:min(88vw, 340px); margin:6px auto 2px; aspect-ratio:1; }
.tictactoe-cell { border:1px solid var(--border); border-radius:16px; background:var(--panel);
  box-shadow:var(--shadow); font-size:min(14vw, 54px); line-height:1; display:grid; place-items:center;
  cursor:var(--ui-cursor, pointer); transition:transform .1s ease, background .15s ease; -webkit-tap-highlight-color:transparent; }
.tictactoe-cell:disabled { cursor:default; }
.tictactoe-cell:not(:disabled):active { transform:scale(.95); }
.tictactoe-cell.win { background:color-mix(in srgb, var(--accent) 22%, var(--panel)); border-color:var(--accent); }
.tictactoe-cell.pop { animation:tictactoe-pop .18s ease; }
@keyframes tictactoe-pop { from { transform:scale(.4); opacity:.3; } to { transform:scale(1); opacity:1; } }
`,

  render(state, el, ctx) {
    const s = state || app.initialState();
    const win = winnerOf(s.cells);
    const full = s.cells.every(Boolean);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "tictactoe-app";

    const hero = document.createElement("header"); hero.className = "tictactoe-hero";
    const hg = document.createElement("span"); hg.className = "tictactoe-hero-glyph"; hg.textContent = "⭕";
    const htxt = document.createElement("div"); htxt.className = "tictactoe-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "tictactoe-hero-title"; h1.textContent = "Tic-Tac-Toe";
    const sub = document.createElement("div"); sub.className = "tictactoe-hero-sub";
    const played = s.wins.x + s.wins.o + s.wins.draw;
    sub.textContent = played ? `${played.toLocaleString()} ${played === 1 ? "round" : "rounds"} played` : "Tap a square to start";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "tictactoe-scroll";

    // Status line
    const status = document.createElement("div"); status.className = "tictactoe-status";
    if (win) status.textContent = `${MARK[win.mark]} ${(win.mark === "x" ? s.x : s.o)?.name || "Player"} wins!`;
    else if (full) status.textContent = "😅 It's a draw";
    else {
      const who = s.next === "x" ? s.x : s.o;
      status.textContent = who ? `${MARK[s.next]} ${who.name}'s turn` : s.next === "x" ? "❌ Tap to be Player 1" : "⭕ Second player, tap a square";
    }
    scroll.appendChild(status);

    // Scoreboard
    const scores = document.createElement("div"); scores.className = "tictactoe-scores";
    scores.append(chip(`❌ ${s.x?.name || "P1"}`, s.wins.x), chip("🤝 Draws", s.wins.draw), chip(`⭕ ${s.o?.name || "P2"}`, s.wins.o));
    scroll.appendChild(scores);

    // Board
    const board = document.createElement("div"); board.className = "tictactoe-board";
    board.setAttribute("role", "grid"); board.setAttribute("aria-label", "Tic-tac-toe board");
    for (let i = 0; i < 9; i++) {
      const cell = document.createElement("button"); cell.type = "button"; cell.className = "tictactoe-cell";
      const mark = s.cells[i];
      cell.textContent = mark ? MARK[mark] : "";
      const rc = `row ${Math.floor(i / 3) + 1}, column ${(i % 3) + 1}`;
      cell.setAttribute("aria-label", mark ? `${mark === "x" ? "Cross" : "Nought"} at ${rc}` : `Empty, ${rc}`);
      if (win && win.line.includes(i)) cell.classList.add("win");
      if (mark) cell.classList.add("pop");
      cell.disabled = !!(mark || s.done);
      cell.onclick = () => ctx.emit({ type: ctx.ev("move"), i });
      board.appendChild(cell);
    }
    scroll.appendChild(board);
    root.appendChild(scroll);

    // Controls
    const bar = document.createElement("div"); bar.className = "tictactoe-bar";
    const again = document.createElement("button"); again.type = "button"; again.className = "tictactoe-btn"; again.style.flex = "1";
    again.textContent = s.done ? "▶︎ Play again" : "↺ Reset board";
    again.onclick = () => ctx.emit({ type: ctx.ev("reset") });
    const fresh = document.createElement("button"); fresh.type = "button"; fresh.className = "tictactoe-btn ghost";
    fresh.textContent = "New players"; fresh.setAttribute("aria-label", "Clear players and scores");
    fresh.onclick = () => ctx.emit({ type: ctx.ev("newgame") });
    bar.append(again, fresh);
    root.appendChild(bar);

    el.appendChild(root);

    function chip(label, n) {
      const c = document.createElement("span"); c.className = "tictactoe-chip";
      const l = document.createElement("span"); l.textContent = label;
      const v = document.createElement("b"); v.textContent = n.toLocaleString();
      c.append(l, v); return c;
    }
  },
});
