// memory.js — a shared memory-match game for the family. Twelve face-down tiles,
// six pairs; tap two, and if they match they stay. Like tic-tac-toe it's ONE
// board everyone folds from the thread's encrypted log — two people on two phones
// play the same game, and the reducer is fully deterministic (no timers), so
// replaying the log always converges. Whoever finds a pair scores. Takeover
// surface (no Chat view) — the board IS the app.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp } from "../apps.js";

const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const PAIRS = 6;
const POOL = ["🐶","🐱","🦊","🐻","🐼","🐨","🐯","🦁","🐸","🐵","🦄","🐙","🦋","🌸","⭐","🍎","🍕","🚀","🎈","🎁","🌈","⚽","🍩","🌵"];

// Build a fresh shuffled deck IN THE HANDLER (Math.random is fine here, never in
// a reducer): pick 6 distinct emoji, duplicate to 12, shuffle, freeze into the
// event so every device folds the identical board.
function newDeck() {
  const pool = POOL.slice();
  for (let i = pool.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [pool[i], pool[j]] = [pool[j], pool[i]]; }
  const picks = pool.slice(0, PAIRS);
  const cards = picks.concat(picks);
  for (let i = cards.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [cards[i], cards[j]] = [cards[j], cards[i]]; }
  return cards.map((emoji, index) => ({ id: index, emoji }));
}

export const app = defineApp({
  name: "memory",
  title: "Memory Match",
  glyph: "🧠",
  places: ["you", "chat"],
  initialState: () => ({ deck: [], matched: [], flipped: [], scores: {}, names: {} }),

  // String-literal event keys so the static linter can see them; render uses
  // ctx.ev(...) so the two never drift.
  events: {
    // Start a fresh game from a handler-built deck. Resets scores + face-up state.
    "memory.new": (s, e) =>
      Array.isArray(e.deck) && e.deck.length
        ? { deck: e.deck.map((c) => ({ id: c.id, emoji: String(c.emoji) })), matched: [], flipped: [], scores: {}, names: {} }
        : s,
    // Flip card i. Fully deterministic — no wall-clock, no timers. A mismatched
    // pair stays face-up until the NEXT tap clears it (that tap starts a new flip).
    "memory.flip": (s, e) => {
      const deck = s.deck || [];
      const i = e.i;
      if (!deck.length || !Number.isInteger(i) || i < 0 || i >= deck.length) return s;
      const matched = s.matched || [];
      const flipped = s.flipped || [];
      if (matched.includes(i) || flipped.includes(i)) return s;
      // A fresh tap after a shown mismatch: clear the old pair, start over with i.
      if (flipped.length === 2) return { ...s, flipped: [i] };
      const newFlipped = [...flipped, i];
      if (newFlipped.length < 2) return { ...s, flipped: newFlipped };
      const [a, b] = newFlipped;
      if (deck[a].emoji === deck[b].emoji) {
        const uid = e.uid || "";
        const scores = { ...(s.scores || {}) };
        const names = { ...(s.names || {}) };
        scores[uid] = (scores[uid] || 0) + 1;
        names[uid] = e.name || "Player";
        return { ...s, matched: [...matched, deck[a].id, deck[b].id], scores, names, flipped: [] };
      }
      // Mismatch — both stay face-up until the next tap.
      return { ...s, flipped: newFlipped };
    },
  },

  commands: {
    "/memory": { desc: "Start a new memory-match game", run: (a, ctx) => { ctx.emit({ type: ctx.ev("new"), deck: newDeck() }); ctx.reply({ text: "New game dealt — tap two tiles to find a pair.", short: "started memory match" }); } },
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.memory-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.memory-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.memory-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.memory-hero-txt { flex:1; min-width:0; }
.memory-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.memory-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.memory-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.memory-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.memory-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.memory-field::placeholder { color:var(--muted); }
.memory-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.memory-btn:hover { filter:brightness(1.05); }
.memory-btn:active { transform:scale(.97); }
.memory-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.memory-btn.icon { min-width:44px; padding:0; font-size:18px; }
.memory-btn:disabled { opacity:.45; cursor:default; }
.memory-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.memory-row { display:flex; align-items:center; gap:12px; }
.memory-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.memory-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.memory-empty-glyph { font-size:44px; line-height:1; }
.memory-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.memory-empty-hint { font-size:13px; max-width:26ch; }
.memory-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .memory-app *, .memory-app *::before, .memory-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.memory-status { text-align:center; font-size:15px; font-weight:650; padding:2px 0; }
.memory-scores { display:flex; gap:8px; justify-content:center; flex-wrap:wrap; }
.memory-win { text-align:center; font-size:16px; font-weight:700; color:var(--accent); padding:4px 0; }
.memory-board { display:grid; grid-template-columns:repeat(4, 1fr); gap:10px;
  width:min(92vw, 380px); margin:6px auto 2px; }
.memory-tile { aspect-ratio:1; border:1px solid var(--border); border-radius:16px; background:var(--panel);
  box-shadow:var(--shadow); font-size:min(11vw, 40px); line-height:1; display:grid; place-items:center;
  cursor:var(--ui-cursor, pointer); transition:transform .1s ease, background .15s ease;
  -webkit-tap-highlight-color:transparent; }
.memory-tile.back { background:color-mix(in srgb, var(--accent) 16%, var(--panel));
  border-color:color-mix(in srgb, var(--accent) 40%, var(--border)); color:var(--accent); }
.memory-tile.matched { opacity:.5; }
.memory-tile:not(:disabled):active { transform:scale(.94); }
.memory-tile:disabled { cursor:default; }
`,

  render(state, el, ctx) {
    const s = state || app.initialState();
    const deck = s.deck || [];
    const matched = s.matched || [];
    const flipped = s.flipped || [];
    const scores = s.scores || {};
    const names = s.names || {};
    const pairs = Math.floor(matched.length / 2);
    const complete = deck.length > 0 && matched.length >= deck.length;

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "memory-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "memory-hero";
    const hg = document.createElement("span"); hg.className = "memory-hero-glyph"; hg.textContent = "🧠";
    const htxt = document.createElement("div"); htxt.className = "memory-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "memory-hero-title"; h1.textContent = "Memory Match";
    const sub = document.createElement("div"); sub.className = "memory-hero-sub";
    sub.textContent = deck.length ? `${pairs.toLocaleString()} of ${PAIRS.toLocaleString()} pairs found` : "Tap New game to start";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "memory-scroll";

    if (!deck.length) {
      const e = document.createElement("div"); e.className = "memory-empty";
      const g = document.createElement("div"); g.className = "memory-empty-glyph"; g.textContent = "🧠";
      const t = document.createElement("div"); t.className = "memory-empty-title"; t.textContent = "No game yet";
      const h = document.createElement("div"); h.className = "memory-empty-hint";
      h.textContent = "Tap New game below (or type /memory) to deal a fresh board.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      // Status + celebration
      const status = document.createElement("div"); status.className = "memory-status";
      status.textContent = `Pairs found ${pairs.toLocaleString()} / ${PAIRS.toLocaleString()}`;
      scroll.appendChild(status);

      if (complete) scroll.appendChild(winLine(scores, names));

      // Scoreboard chips
      const uids = Object.keys(scores).filter((u) => scores[u] > 0);
      if (uids.length) {
        const board = document.createElement("div"); board.className = "memory-scores";
        for (const u of uids.sort((a, b) => scores[b] - scores[a])) {
          const chip = document.createElement("span"); chip.className = "memory-chip";
          chip.textContent = `🧠 ${names[u] || "Player"} ${scores[u].toLocaleString()}`;
          board.appendChild(chip);
        }
        scroll.appendChild(board);
      }

      // Board — 4 columns for 12 tiles
      const grid = document.createElement("div"); grid.className = "memory-board";
      grid.setAttribute("role", "grid"); grid.setAttribute("aria-label", "Memory match board");
      for (let idx = 0; idx < deck.length; idx++) {
        const cardObj = deck[idx];
        const isMatched = matched.includes(cardObj.id);
        const isUp = flipped.includes(idx) || isMatched;
        const tile = document.createElement("button"); tile.type = "button";
        tile.className = "memory-tile" + (isUp ? "" : " back") + (isMatched ? " matched" : "");
        tile.textContent = isUp ? cardObj.emoji : "❔";
        const rc = `row ${Math.floor(idx / 4) + 1}, column ${(idx % 4) + 1}`;
        tile.setAttribute("aria-label", isMatched ? `Matched ${cardObj.emoji}, ${rc}` : isUp ? `Showing ${cardObj.emoji}, ${rc}` : `Face-down card, ${rc}`);
        // Disabled when already up (matched, or shown in the current pair).
        tile.disabled = isUp;
        tile.onclick = () => ctx.emit({ type: ctx.ev("flip"), i: idx });
        grid.appendChild(tile);
      }
      scroll.appendChild(grid);
    }
    root.appendChild(scroll);

    // Sticky bar — New game
    const bar = document.createElement("div"); bar.className = "memory-bar";
    const fresh = document.createElement("button"); fresh.type = "button"; fresh.className = "memory-btn"; fresh.style.flex = "1";
    fresh.textContent = "🔄 New game"; fresh.setAttribute("aria-label", "Deal a new game");
    fresh.onclick = () => ctx.emit({ type: ctx.ev("new"), deck: newDeck() });
    bar.appendChild(fresh);
    root.appendChild(bar);

    el.appendChild(root);
  },
});

// Name the top scorer when the board is cleared (handles a tie).
function winLine(scores, names) {
  const line = document.createElement("div"); line.className = "memory-win";
  const uids = Object.keys(scores);
  const top = uids.reduce((m, u) => Math.max(m, scores[u]), 0);
  const leaders = uids.filter((u) => scores[u] === top).map((u) => names[u] || "Player");
  if (!leaders.length || top === 0) line.textContent = "🎉 Board cleared!";
  else if (leaders.length === 1) line.textContent = `🎉 ${leaders[0]} wins with ${plural(top, "pair", "pairs")}!`;
  else line.textContent = `🎉 It's a tie — ${leaders.join(" & ")} with ${plural(top, "pair", "pairs")} each!`;
  return line;
}
