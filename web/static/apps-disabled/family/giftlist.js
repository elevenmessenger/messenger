// giftlist.js — a private gift list you keep to YOURSELF. Jot ideas for the
// people you buy for ("Mum: that ceramic mug", "Sam: hiking socks"), grouped by
// recipient, and tick each off once you've bought it. Deliberately places:
// ["you"] only — a gift list is a surprise, so it must never fold into a shared
// thread where the recipient could read it. That's why this app has no
// chatMessage / companion projection: there's no chat to project into.
//
// Reference member app — embeds the shared family design system (DESIGN.md);
// links inside an idea are linkified via richTokens from ../format.js.
import { defineApp, namespace, addItem, updateItem, removeItem, partitionByGrace, DONE_GRACE_MS } from "../apps.js";
import { richTokens } from "../format.js";

const N = namespace("giftlist");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Build DOM nodes for an idea string, turning any URL into a real <a> (never
// innerHTML): richTokens is pure + flat, so a link token becomes an anchor and
// everything else a text node — XSS-safe by construction.
function ideaNodes(text) {
  const frag = document.createDocumentFragment();
  for (const t of richTokens(text)) {
    if (t.href) {
      const a = document.createElement("a");
      a.href = t.href; a.textContent = t.text; a.target = "_blank"; a.rel = "noopener noreferrer";
      a.style.color = "var(--link)";
      frag.appendChild(a);
    } else {
      frag.appendChild(document.createTextNode(t.text));
    }
  }
  return frag;
}

export const app = defineApp({
  name: "giftlist",
  title: "Gift list",
  glyph: "🎁",
  places: ["you"], // PRIVATE — a surprise never belongs in a shared thread.
  initialState: () => ({ items: [] }),

  // String-literal keys so the static linter sees them; render/commands use
  // ctx.ev(...) so the two can't drift. Data rides our own fields (recipient/
  // idea) — never name/ts/uid, which the transport owns.
  events: {
    "giftlist.add": (s, e) =>
      e.id && typeof e.recipient === "string" && e.recipient.trim() && typeof e.idea === "string" && e.idea.trim()
        ? { items: addItem(s.items, {
            id: e.id,
            recipient: e.recipient.trim().slice(0, 60),
            idea: e.idea.trim().slice(0, 200),
            done: false, doneAt: 0, ts: e.ts || 0,
          }) }
        : s,
    // "Bought" is just done=true; doneAt stamps the grace window for the tuck.
    "giftlist.buy": (s, e) => ({ items: updateItem(s.items, e.id, { done: true, doneAt: e.ts || 0 }) }),
    "giftlist.unbuy": (s, e) => ({ items: updateItem(s.items, e.id, { done: false, doneAt: 0 }) }),
    "giftlist.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/gift": { desc: "Add a gift idea", args: "<recipient>: <idea>", run: (a, ctx) => addGift(a, ctx) },
  },
  composerPlaceholder: "Add a gift idea…",
  // No chatMessage on purpose: places:["you"], so there is no companion chat.

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.giftlist-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.giftlist-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.giftlist-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.giftlist-hero-txt { flex:1; min-width:0; }
.giftlist-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.giftlist-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.giftlist-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.giftlist-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.giftlist-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.giftlist-field::placeholder { color:var(--muted); }
.giftlist-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.giftlist-btn:hover { filter:brightness(1.05); }
.giftlist-btn:active { transform:scale(.97); }
.giftlist-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.giftlist-btn.icon { min-width:44px; padding:0; font-size:18px; }
.giftlist-btn:disabled { opacity:.45; cursor:default; }
.giftlist-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.giftlist-row { display:flex; align-items:center; gap:12px; }
.giftlist-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.giftlist-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.giftlist-empty-glyph { font-size:44px; line-height:1; }
.giftlist-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.giftlist-empty-hint { font-size:13px; max-width:26ch; }
.giftlist-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .giftlist-app *, .giftlist-app *::before, .giftlist-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.giftlist-bar { flex-wrap:wrap; }
.giftlist-who { flex:0 0 40%; }
.giftlist-idea { flex:1 1 40%; }
.giftlist-recip { font-size:12.5px; font-weight:700; letter-spacing:.02em;
  color:var(--ink); margin:8px 4px 2px; display:flex; align-items:center; gap:8px; }
.giftlist-item { padding:6px 4px; border-bottom:1px solid var(--border); }
.giftlist-check { flex:0 0 auto; width:26px; height:26px; border-radius:999px; border:2px solid var(--border);
  background:var(--bg); display:grid; place-items:center; font-size:15px; cursor:var(--ui-cursor, pointer);
  transition:transform .15s ease, background .15s ease, border-color .15s ease; padding:0; }
.giftlist-check[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
.giftlist-check:active { transform:scale(.88); }
.giftlist-text { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.giftlist-item.done .giftlist-text { color:var(--muted); text-decoration:line-through; }
.giftlist-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.giftlist-x:hover { color:var(--danger); }
.giftlist-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:2px 4px 0; }
`,

  render(state, el, ctx) {
    // paint() redraws from the latest state + the clock; a light ticker re-runs
    // it while any item is still inside its grace window so the "Bought" tuck
    // settles without a new event (reading the clock in render is correct).
    const paint = () => {
      const all = (ctx.getState() && ctx.getState().items) || (state && state.items) || [];
      const now = Date.now();
      const recipients = [...new Set(all.map((i) => i.recipient))];

      const scrollTop = el.querySelector(".giftlist-scroll")?.scrollTop || 0;
      el.replaceChildren();

      const root = document.createElement("div"); root.className = "giftlist-app";

      const hero = document.createElement("header"); hero.className = "giftlist-hero";
      const hg = document.createElement("span"); hg.className = "giftlist-hero-glyph"; hg.textContent = "🎁";
      const htxt = document.createElement("div"); htxt.className = "giftlist-hero-txt";
      const h1 = document.createElement("h1"); h1.className = "giftlist-hero-title"; h1.textContent = "Gift list";
      const sub = document.createElement("div"); sub.className = "giftlist-hero-sub";
      sub.textContent = all.length
        ? `${plural(all.length, "idea", "ideas")} · ${plural(recipients.length, "person", "people")}`
        : "Keep your gift ideas here";
      htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

      const scroll = document.createElement("div"); scroll.className = "giftlist-scroll";
      if (!all.length) {
        scroll.appendChild(emptyState());
      } else {
        for (const recip of recipients) {
          const mine = all.filter((i) => i.recipient === recip);
          // Same tuck rule as grocery: bought (done) items linger in a grace
          // window, then settle into the muted "Bought" area. partitionByGrace
          // takes the FULL list — (items, doneAtOf, now, graceMs) → {active,
          // grace, archived}; show not-bought + still-lingering together.
          const { active: notBought, grace, archived } = partitionByGrace(mine, (i) => i.doneAt, now, DONE_GRACE_MS);
          const active = notBought.concat(grace);
          const bought = archived;

          const head = document.createElement("div"); head.className = "giftlist-recip";
          const name = document.createElement("span"); name.textContent = recip;
          const chip = document.createElement("span"); chip.className = "giftlist-chip";
          chip.textContent = plural(active.length, "idea", "ideas");
          head.append(name, chip); scroll.appendChild(head);

          const card = document.createElement("div"); card.className = "giftlist-card";
          if (!active.length) {
            const p = document.createElement("div"); p.className = "giftlist-empty-hint";
            p.style.padding = "6px 4px"; p.textContent = "All bought for " + recip + " 🎉";
            card.appendChild(p);
          }
          for (const it of active) card.appendChild(itemRow(it, ctx));
          scroll.appendChild(card);

          if (bought.length) {
            const sec = document.createElement("div"); sec.className = "giftlist-section";
            sec.textContent = `Bought · ${bought.length.toLocaleString()}`;
            scroll.appendChild(sec);
            const bc = document.createElement("div"); bc.className = "giftlist-card";
            for (const it of bought) bc.appendChild(itemRow(it, ctx));
            scroll.appendChild(bc);
          }
        }
      }
      scroll.scrollTop = scrollTop;
      root.appendChild(scroll);

      const form = document.createElement("form"); form.className = "giftlist-bar";
      const who = document.createElement("input"); who.className = "giftlist-field giftlist-who";
      who.placeholder = "For whom"; who.setAttribute("aria-label", "Gift recipient"); who.autocomplete = "off";
      const idea = document.createElement("input"); idea.className = "giftlist-field giftlist-idea";
      idea.placeholder = "Idea"; idea.setAttribute("aria-label", "Gift idea"); idea.autocomplete = "off";
      const addBtn = document.createElement("button"); addBtn.type = "submit"; addBtn.className = "giftlist-btn";
      addBtn.textContent = "Add";
      form.append(who, idea, addBtn);
      form.onsubmit = (e) => {
        e.preventDefault();
        const recipient = who.value.trim(); const text = idea.value.trim();
        if (!recipient || !text) return;
        ctx.emit({ type: ctx.ev("add"), id: ctx.id(), recipient, idea: text });
        idea.value = ""; idea.focus();
      };
      root.appendChild(form);
      el.appendChild(root);
    };

    paint();
    ctx.interval(() => {
      const items = (ctx.getState() && ctx.getState().items) || [];
      const now = Date.now();
      if (items.some((i) => i.done && i.doneAt && now - i.doneAt < DONE_GRACE_MS)) paint();
    }, 280);
  },
});

function itemRow(it, ctx) {
  const row = document.createElement("div");
  row.className = "giftlist-row giftlist-item" + (it.done ? " done" : "");
  const check = document.createElement("button");
  check.type = "button"; check.className = "giftlist-check";
  check.setAttribute("aria-pressed", it.done ? "true" : "false");
  check.setAttribute("aria-label", it.done ? `Mark “${it.idea}” not bought` : `Mark “${it.idea}” bought`);
  check.textContent = it.done ? "✓" : "";
  check.onclick = () => ctx.emit({ type: ctx.ev(it.done ? "unbuy" : "buy"), id: it.id });
  const text = document.createElement("span");
  text.className = "giftlist-text";
  text.appendChild(ideaNodes(it.idea)); // links become real <a> nodes, never innerHTML
  const x = document.createElement("button");
  x.type = "button"; x.className = "giftlist-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove “${it.idea}”`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(check, text, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "giftlist-empty";
  const g = document.createElement("div"); g.className = "giftlist-empty-glyph"; g.textContent = "🎁";
  const t = document.createElement("div"); t.className = "giftlist-empty-title"; t.textContent = "No gift ideas yet";
  const h = document.createElement("div"); h.className = "giftlist-empty-hint";
  h.textContent = "Add an idea below, or type /gift Mum: a cosy scarf — it stays private to you.";
  e.append(g, t, h); return e;
}

// "/gift <recipient>: <idea>" — split on the FIRST colon so the idea may itself
// contain one ("Sam: tickets to 20:00 show").
function addGift(args, ctx) {
  const raw = (args || "").trim();
  const colon = raw.indexOf(":");
  if (colon === -1) return ctx.reply({ text: "Usage: /gift <recipient>: <idea> — e.g. /gift Mum: a cosy scarf" });
  const recipient = raw.slice(0, colon).trim();
  const idea = raw.slice(colon + 1).trim();
  if (!recipient || !idea) return ctx.reply({ text: "Usage: /gift <recipient>: <idea> — e.g. /gift Mum: a cosy scarf" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), recipient, idea });
  ctx.reply({ text: `Added a gift idea for ${recipient}.`, short: `gift idea for ${recipient}` });
}
