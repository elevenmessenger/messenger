// allowance.js — a pocket-money ledger for the family. Keep a running balance
// per kid: log the £1 for tidying their room (＋ Earn) and the £2.50 they spent
// on sweets (− Spend), and the tile up top shows what each one actually has.
// Add it to the family group (or keep it private) — everyone folds the same
// encrypted log, so a top-up on one phone shows on the others a moment later
// and the server only ever holds ciphertext. Companion shape: /allowance Mia 5
// pocket money from any chat files an entry, and each entry reads as an action
// line in the Chat view.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("allowance");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Money is always shown with the minus baked in (an en-dash, not a hyphen) so a
// debt reads the same everywhere. £42.50, −£3.00. Two decimals, locale-grouped.
const fmt = (n) =>
  (n < 0 ? "−" : "") + "£" + Math.abs(n).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });
// A ledger line always carries an explicit + or − so the sign is never colour
// alone (accessibility): +£1.00 earned, −£2.50 spent.
const signed = (n) => (n < 0 ? "−" : "+") + "£" + Math.abs(n).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });

// Day grouping for the ledger — the same "Today / Yesterday / weekday" shape the
// rest of the pack uses. Derived from e.ts at render time, never in a fold.
const dayKey = (ts) => { const d = new Date(ts); return `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`; };
const dayLabel = (ts) => {
  const d = new Date(ts), t = new Date();
  const same = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (same(d, t)) return "Today";
  if (same(d, y)) return "Yesterday";
  return d.toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
};

// Transient composer state (which way the toggle points) — module-level, not
// folded, exactly like gratitude's kind picker. +1 = Earn, −1 = Spend.
let draftSign = 1;

export const app = defineApp({
  name: "allowance",
  title: "Allowance",
  glyph: "🪙",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are plain string literals (not computed `[N.ev()]`) so the static
  // linter can see them; render/commands use ctx.ev(...) so the two never drift.
  events: {
    // One ledger entry. `amount` is a SIGNED number — positive earned, negative
    // spent — validated in the reducer; malformed folds to a no-op. `by` is who
    // logged it (read from the transport's e.name, never set on emit).
    "allowance.entry": (s, e) => {
      const amount = Number(e.amount);
      if (!e.id || typeof e.kid !== "string" || !e.kid.trim() || !Number.isFinite(amount) || amount === 0) return s;
      return {
        items: addItem(s.items, {
          id: e.id,
          kid: e.kid.trim().slice(0, 40),
          amount,
          note: typeof e.note === "string" ? e.note.trim().slice(0, 120) : "",
          by: e.name || "",
          ts: e.ts || 0,
        }),
      };
    },
    "allowance.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/allowance": {
      desc: "Log pocket money (negative amount = spent)",
      args: "<kid> <amount> <note>",
      run: (a, ctx) => logEntry(a, ctx),
    },
  },
  composerPlaceholder: "Log pocket money…",

  // Companion: each entry reads as an action line in the Chat view.
  chatMessage(e) {
    if (e.type !== N.ev("entry")) return null;
    const amount = Number(e.amount);
    if (!e.kid || !Number.isFinite(amount)) return null;
    const note = typeof e.note === "string" && e.note.trim() ? ` — ${e.note.trim()}` : "";
    return { text: `${e.kid} ${signed(amount)}${note}`, action: true };
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.allowance-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.allowance-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.allowance-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.allowance-hero-txt { flex:1; min-width:0; }
.allowance-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.allowance-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.allowance-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.allowance-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.allowance-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.allowance-field::placeholder { color:var(--muted); }
.allowance-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.allowance-btn:hover { filter:brightness(1.05); }
.allowance-btn:active { transform:scale(.97); }
.allowance-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.allowance-btn.icon { min-width:44px; padding:0; font-size:18px; }
.allowance-btn:disabled { opacity:.45; cursor:default; }
.allowance-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.allowance-row { display:flex; align-items:center; gap:12px; }
.allowance-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.allowance-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.allowance-empty-glyph { font-size:44px; line-height:1; }
.allowance-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.allowance-empty-hint { font-size:13px; max-width:26ch; }
.allowance-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .allowance-app *, .allowance-app *::before, .allowance-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
/* Stat tiles — a wrapping row of balance cards, big number over a muted label. */
.allowance-tiles { display:flex; flex-wrap:wrap; gap:10px; }
.allowance-tile { flex:1 1 120px; min-width:120px; display:flex; flex-direction:column; gap:4px; }
.allowance-tile-num { font-size:24px; font-weight:700; letter-spacing:-0.01em;
  font-variant-numeric:tabular-nums; line-height:1.1; display:flex; align-items:center; gap:6px; }
.allowance-tile.warn .allowance-tile-num { color:var(--warn); }
.allowance-tile-owe { font-size:15px; }
.allowance-tile-label { font-size:12.5px; font-weight:600; color:var(--muted);
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.allowance-day { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.allowance-entry { display:flex; align-items:center; gap:11px; padding:4px 2px; }
.allowance-entry-body { flex:1; min-width:0; }
.allowance-entry-line { font-size:15px; overflow-wrap:anywhere; }
.allowance-entry-meta { font-size:11.5px; color:var(--muted); margin-top:1px; }
.allowance-amt { flex:0 0 auto; font-size:15px; font-weight:700; font-variant-numeric:tabular-nums; }
.allowance-amt.plus { color:var(--accent); }
.allowance-amt.minus { color:var(--muted); }
.allowance-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:16px;
  min-width:34px; min-height:34px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.allowance-x:hover { color:var(--danger); }
.allowance-toggle { display:flex; gap:6px; }
.allowance-seg { min-height:44px; min-width:44px; padding:0 12px; border:1px solid var(--border);
  border-radius:12px; background:var(--bg); color:var(--ink); font-size:14px; font-weight:650;
  cursor:var(--ui-cursor, pointer); transition:transform .12s ease; }
.allowance-seg[aria-pressed="true"] { background:var(--accent); color:var(--accent-ink); border-color:var(--accent); }
.allowance-seg:active { transform:scale(.96); }
.allowance-composer { display:flex; flex-direction:column; gap:8px; padding:10px 14px 0;
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.allowance-composer-row { display:flex; gap:8px; }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])];

    // Per-kid balances, in first-seen order (a stable, insertion-ordered map).
    const balances = new Map(); // kid -> running total
    for (const it of items) balances.set(it.kid, (balances.get(it.kid) || 0) + it.amount);
    const kids = [...balances.entries()]; // [ [kid, balance], … ]
    const saved = kids.reduce((sum, [, bal]) => sum + Math.max(bal, 0), 0);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "allowance-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "allowance-hero";
    const hg = document.createElement("span"); hg.className = "allowance-hero-glyph"; hg.textContent = "🪙";
    const htxt = document.createElement("div"); htxt.className = "allowance-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "allowance-hero-title"; h1.textContent = "Allowance";
    const sub = document.createElement("div"); sub.className = "allowance-hero-sub";
    sub.textContent = kids.length ? `${plural(kids.length, "kid", "kids")} · ${fmt(saved)} saved` : "Log the first bit of pocket money";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — stat tiles, then the ledger newest-first grouped by day.
    const scroll = document.createElement("div"); scroll.className = "allowance-scroll";

    if (!items.length) {
      scroll.appendChild(emptyState());
    } else {
      const tiles = document.createElement("div"); tiles.className = "allowance-tiles";
      for (const [kid, bal] of kids) tiles.appendChild(balanceTile(kid, bal));
      scroll.appendChild(tiles);

      const ledger = [...items].sort((a, b) => b.ts - a.ts);
      let lastDay = null;
      for (const it of ledger) {
        const dk = dayKey(it.ts);
        if (dk !== lastDay) {
          lastDay = dk;
          const d = document.createElement("div"); d.className = "allowance-day"; d.textContent = dayLabel(it.ts);
          scroll.appendChild(d);
        }
        scroll.appendChild(entryRow(it, ctx));
      }
    }
    root.appendChild(scroll);

    // Composer: kid + amount + note, an Earn/Spend sign toggle, and Add.
    const composer = document.createElement("div"); composer.className = "allowance-composer";

    const topRow = document.createElement("div"); topRow.className = "allowance-composer-row";
    const kidInput = document.createElement("input"); kidInput.className = "allowance-field";
    kidInput.placeholder = "Kid"; kidInput.setAttribute("aria-label", "Kid's name"); kidInput.autocomplete = "off";
    kidInput.style.flex = "1 1 40%";
    const amtInput = document.createElement("input"); amtInput.className = "allowance-field";
    amtInput.placeholder = "0.00"; amtInput.setAttribute("aria-label", "Amount"); amtInput.autocomplete = "off";
    amtInput.inputMode = "decimal"; amtInput.type = "text"; amtInput.style.flex = "1 1 30%";
    topRow.append(kidInput, amtInput);

    const bottomRow = document.createElement("div"); bottomRow.className = "allowance-composer-row";
    const noteInput = document.createElement("input"); noteInput.className = "allowance-field";
    noteInput.placeholder = "What for? (optional)"; noteInput.setAttribute("aria-label", "Note"); noteInput.autocomplete = "off";

    // The Earn / Spend segmented toggle: two aria-pressed buttons setting the sign.
    const toggle = document.createElement("div"); toggle.className = "allowance-toggle"; toggle.setAttribute("role", "group");
    toggle.setAttribute("aria-label", "Earn or spend");
    const earnBtn = document.createElement("button"); earnBtn.type = "button"; earnBtn.className = "allowance-seg"; earnBtn.textContent = "＋ Earn";
    const spendBtn = document.createElement("button"); spendBtn.type = "button"; spendBtn.className = "allowance-seg"; spendBtn.textContent = "− Spend";
    const paintToggle = () => {
      earnBtn.setAttribute("aria-pressed", draftSign > 0 ? "true" : "false");
      spendBtn.setAttribute("aria-pressed", draftSign < 0 ? "true" : "false");
    };
    earnBtn.onclick = () => { draftSign = 1; paintToggle(); amtInput.focus(); };
    spendBtn.onclick = () => { draftSign = -1; paintToggle(); amtInput.focus(); };
    paintToggle();
    toggle.append(earnBtn, spendBtn);

    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "allowance-btn"; addBtn.textContent = "Add";
    bottomRow.append(noteInput, toggle, addBtn);

    // NO <form> submission — the sandbox has no allow-forms, so a real submit
    // logs an error even when preventDefault'd. Plain container + type="button"
    // + onclick; Enter is wired via keydown on every text field. Only the
    // primary Add goes through submit(); the Earn/Spend toggle keeps its own
    // onclick (and is already type="button").
    const bar = document.createElement("div"); bar.className = "allowance-bar";
    bar.style.padding = "0"; bar.style.border = "none"; bar.style.background = "transparent";
    bar.append(bottomRow);

    composer.append(topRow, bar);
    const submit = () => {
      const kid = kidInput.value.trim();
      const mag = Math.abs(Number(amtInput.value));
      if (!kid || !Number.isFinite(mag) || mag === 0) { kidInput.focus(); return; }
      const amount = Math.round(mag * 100) / 100 * draftSign; // signed, 2dp
      ctx.emit({ type: ctx.ev("entry"), id: ctx.id(), kid, amount, note: noteInput.value.trim() });
      amtInput.value = ""; noteInput.value = ""; kidInput.focus();
    };
    addBtn.onclick = submit;
    for (const f of [kidInput, amtInput, noteInput]) {
      f.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    }
    root.appendChild(composer);
    el.appendChild(root);
  },
});

// A balance stat tile: kid name label under a big tabular-nums total. A debt
// gets the warn colour AND a "⚠︎ owes" glyph, so it never reads by colour alone.
function balanceTile(kid, bal) {
  const owes = bal < 0;
  const card = document.createElement("div");
  card.className = "allowance-card allowance-tile" + (owes ? " warn" : "");
  const num = document.createElement("div"); num.className = "allowance-tile-num";
  const val = document.createElement("span"); val.textContent = fmt(bal);
  num.appendChild(val);
  if (owes) { const o = document.createElement("span"); o.className = "allowance-tile-owe"; o.textContent = "⚠︎ owes"; num.appendChild(o); }
  const label = document.createElement("div"); label.className = "allowance-tile-label"; label.textContent = kid;
  card.setAttribute("aria-label", `${kid}: balance ${fmt(bal)}${owes ? " — owes money" : ""}`);
  card.append(num, label);
  return card;
}

// One ledger line: kid · note, its signed amount, and a remove button.
function entryRow(it, ctx) {
  const row = document.createElement("div"); row.className = "allowance-row allowance-entry";
  const body = document.createElement("div"); body.className = "allowance-entry-body";
  const line = document.createElement("div"); line.className = "allowance-entry-line";
  line.textContent = it.note ? `${it.kid} · ${it.note}` : it.kid;
  const meta = document.createElement("div"); meta.className = "allowance-entry-meta";
  const time = it.ts ? new Date(it.ts).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" }) : "";
  meta.textContent = [time, it.by].filter(Boolean).join(" · ");
  body.append(line, meta);
  const amt = document.createElement("div");
  amt.className = "allowance-amt " + (it.amount < 0 ? "minus" : "plus");
  amt.textContent = signed(it.amount);
  const x = document.createElement("button"); x.type = "button"; x.className = "allowance-x";
  x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.kid} ${signed(it.amount)} entry`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(body, amt, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "allowance-empty";
  const g = document.createElement("div"); g.className = "allowance-empty-glyph"; g.textContent = "🪙";
  const t = document.createElement("div"); t.className = "allowance-empty-title"; t.textContent = "No pocket money yet";
  const h = document.createElement("div"); h.className = "allowance-empty-hint";
  h.textContent = "Log an earn or a spend below, or type /allowance Mia 5 chores from any chat.";
  e.append(g, t, h); return e;
}

// The command core: /allowance <kid> <amount> <note>. The amount may lead with a
// minus for a spend; anything after the number is the note.
function logEntry(args, ctx) {
  const raw = (args || "").trim();
  if (!raw) return ctx.reply({ text: "Usage: /allowance <kid> <amount> <note> — e.g. /allowance Mia 5 pocket money, or /allowance Mia -2.50 sweets" });
  const parts = raw.split(/\s+/);
  const kid = parts.shift();
  const amount = Math.round(Number(parts.shift()) * 100) / 100;
  if (!kid || !Number.isFinite(amount) || amount === 0) {
    return ctx.reply({ text: "Give a kid and a non-zero amount — e.g. /allowance Mia 5 pocket money (use a leading − for spending)." });
  }
  const note = parts.join(" ");
  ctx.emit({ type: ctx.ev("entry"), id: ctx.id(), kid, amount, note });
  ctx.reply({ text: `Logged ${signed(amount)} for ${kid}${note ? ` — ${note}` : ""}.`, short: `${kid} ${signed(amount)}` });
}
