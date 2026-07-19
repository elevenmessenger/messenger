// grocery.js — the shared shopping & errands list for a couple or a family.
// Add to your private chat with your spouse (or the family group): one list,
// folded from the thread's encrypted log, so an add on your phone shows on
// theirs a moment later and the server only ever holds ciphertext. Companion
// shape: /grocery milk from any chat files an item; plain text in its own Chat
// view does the same; check-offs linger a beat then tuck into "In the cart".
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, updateItem, removeItem, partitionByGrace, DONE_GRACE_MS } from "../apps.js";

const N = namespace("grocery");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

export const app = defineApp({
  name: "grocery",
  title: "Groceries",
  glyph: "🛒",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are written as string literals (not computed `[N.ev()]`) so the
  // static linter can see them; render/commands still use ctx.ev(...) so the
  // two never drift. Every key is prefixed with the app name — hard rule 8.
  events: {
    // Idempotent add: a text and a fresh id. `by` is who added it (read from
    // the transport's e.name — never set on emit).
    "grocery.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 120), done: false, doneAt: 0, by: e.name || "" }) }
        : s,
    // Toggle: doneAt stamps the grace window so render can animate the tuck.
    "grocery.check": (s, e) => ({ items: updateItem(s.items, e.id, { done: true, doneAt: e.ts || 0 }) }),
    "grocery.uncheck": (s, e) => ({ items: updateItem(s.items, e.id, { done: false, doneAt: 0 }) }),
    "grocery.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
    // Clear the cart — drop everything already checked.
    "grocery.clear": (s) => ({ items: (s.items || []).filter((i) => !i.done) }),
  },

  commands: {
    "/grocery": { desc: "Add to the shopping list", args: "<item>", run: (a, ctx) => addItems(a, ctx, "/grocery") },
    "/add": { desc: "Add to the shopping list", args: "<item>", local: true, run: (a, ctx) => addItems(a, ctx, "/add") },
  },
  defaultCommand: "/add",
  composerPlaceholder: "Add an item…",

  // Companion: adds read as an action line in the chat; check-offs stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: `added ${e.text} to the list`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.grocery-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.grocery-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.grocery-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.grocery-hero-txt { flex:1; min-width:0; }
.grocery-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.grocery-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.grocery-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.grocery-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.grocery-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.grocery-field::placeholder { color:var(--muted); }
.grocery-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.grocery-btn:hover { filter:brightness(1.05); }
.grocery-btn:active { transform:scale(.97); }
.grocery-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.grocery-btn.icon { min-width:44px; padding:0; font-size:18px; }
.grocery-btn:disabled { opacity:.45; cursor:default; }
.grocery-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.grocery-row { display:flex; align-items:center; gap:12px; }
.grocery-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.grocery-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.grocery-empty-glyph { font-size:44px; line-height:1; }
.grocery-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.grocery-empty-hint { font-size:13px; max-width:26ch; }
.grocery-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .grocery-app *, .grocery-app *::before, .grocery-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.grocery-item { padding:6px 4px; border-bottom:1px solid var(--border); }
.grocery-check { flex:0 0 auto; width:26px; height:26px; border-radius:999px; border:2px solid var(--border);
  background:var(--bg); display:grid; place-items:center; font-size:15px; cursor:var(--ui-cursor, pointer);
  transition:transform .15s ease, background .15s ease, border-color .15s ease; padding:0; }
.grocery-check[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
.grocery-check:active { transform:scale(.88); }
.grocery-text { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.grocery-by { color:var(--muted); font-size:11.5px; margin-left:6px; }
.grocery-item.done .grocery-text { color:var(--muted); text-decoration:line-through; }
.grocery-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.grocery-x:hover { color:var(--danger); }
.grocery-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; display:flex; align-items:center; gap:8px; }
.grocery-section .grocery-clear { margin-left:auto; background:none; border:none; color:var(--link);
  font-size:12px; font-weight:650; cursor:var(--ui-cursor, pointer); padding:4px 6px; }
`,

  render(state, el, ctx) {
    // paint() draws the whole surface from the latest state + the current
    // clock; a light ticker re-runs it so the grace-window tuck settles even
    // when no new event arrives. Reading the clock in render (never in a fold)
    // is exactly right — see DESIGN.md / the authoring guide.
    const paint = () => {
      const all = (ctx.getState() && ctx.getState().items) || (state && state.items) || [];
      const now = Date.now();
      // partitionByGrace(items, doneAtOf, now, graceMs) → { active, grace, archived }.
      // active = not-done; grace = just-checked, still lingering in place;
      // archived = settled into the cart. Show (active + grace) up top.
      const { active: notDone, grace, archived } = partitionByGrace(all, (i) => i.doneAt, now, DONE_GRACE_MS);
      const active = notDone.concat(grace);
      const inCart = archived;

      const scrollTop = el.querySelector(".grocery-scroll")?.scrollTop || 0;
      el.replaceChildren();

      const app = document.createElement("div");
      app.className = "grocery-app";

      const hero = document.createElement("header");
      hero.className = "grocery-hero";
      const hg = document.createElement("span"); hg.className = "grocery-hero-glyph"; hg.textContent = "🛒";
      const htxt = document.createElement("div"); htxt.className = "grocery-hero-txt";
      const h1 = document.createElement("h1"); h1.className = "grocery-hero-title"; h1.textContent = "Groceries";
      const sub = document.createElement("div"); sub.className = "grocery-hero-sub";
      sub.textContent = active.length
        ? `${plural(active.length, "item", "items")} to buy · ${inCart.length.toLocaleString()} in cart`
        : inCart.length ? "All done — nice run 🎉" : "Nothing on the list yet";
      htxt.append(h1, sub); hero.append(hg, htxt);
      app.appendChild(hero);

      const scroll = document.createElement("div");
      scroll.className = "grocery-scroll";

      if (!all.length) {
        scroll.appendChild(emptyState());
      } else {
        const list = document.createElement("div"); list.className = "grocery-card";
        if (!active.length) {
          const p = document.createElement("div"); p.className = "grocery-empty-hint";
          p.style.padding = "8px 4px"; p.textContent = "Cart's packed. Add the next thing below.";
          list.appendChild(p);
        }
        for (const it of active) list.appendChild(itemRow(it, ctx));
        scroll.appendChild(list);

        if (inCart.length) {
          const secWrap = document.createElement("div"); secWrap.className = "grocery-section";
          const label = document.createElement("span"); label.textContent = `In the cart · ${inCart.length.toLocaleString()}`;
          const clear = document.createElement("button"); clear.type = "button"; clear.className = "grocery-clear";
          clear.textContent = "Clear"; clear.setAttribute("aria-label", "Clear checked items");
          clear.onclick = () => ctx.emit({ type: ctx.ev("clear") });
          secWrap.append(label, clear);
          scroll.appendChild(secWrap);
          const cart = document.createElement("div"); cart.className = "grocery-card";
          for (const it of inCart) cart.appendChild(itemRow(it, ctx));
          scroll.appendChild(cart);
        }
      }
      scroll.scrollTop = scrollTop;
      app.appendChild(scroll);

      // NO <form> submission: the sandbox has no allow-forms, so a real submit
      // logs "Blocked form submission" even when preventDefault'd. Use a plain
      // container + type="button" + onclick, and wire Enter via keydown.
      const bar = document.createElement("div"); bar.className = "grocery-bar";
      const input = document.createElement("input"); input.className = "grocery-field";
      input.placeholder = "Add an item…"; input.setAttribute("aria-label", "Add a grocery item"); input.autocomplete = "off";
      const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "grocery-btn";
      addBtn.textContent = "Add";
      const submit = () => {
        const text = input.value.trim();
        if (!text) return;
        ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
        input.value = ""; input.focus();
      };
      addBtn.onclick = submit;
      input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
      bar.append(input, addBtn);
      app.appendChild(bar);
      el.appendChild(app);
    };

    paint();
    // Cheap ticker: repaints only while an item is still inside the grace
    // window, so the "In the cart" tuck animates without a new event.
    ctx.interval(() => {
      const items = (ctx.getState() && ctx.getState().items) || [];
      const now = Date.now();
      if (items.some((i) => i.done && i.doneAt && now - i.doneAt < DONE_GRACE_MS)) paint();
    }, 280);
  },
});

function itemRow(it, ctx) {
  const row = document.createElement("div");
  row.className = "grocery-row grocery-item" + (it.done ? " done" : "");
  const check = document.createElement("button");
  check.type = "button"; check.className = "grocery-check";
  check.setAttribute("aria-pressed", it.done ? "true" : "false");
  check.setAttribute("aria-label", it.done ? `Uncheck ${it.text}` : `Check off ${it.text}`);
  check.textContent = it.done ? "✓" : "";
  check.onclick = () => ctx.emit({ type: ctx.ev(it.done ? "uncheck" : "check"), id: it.id });
  const text = document.createElement("span");
  text.className = "grocery-text"; text.textContent = it.text;
  if (it.by) { const by = document.createElement("span"); by.className = "grocery-by"; by.textContent = "· " + it.by; text.appendChild(by); }
  const x = document.createElement("button");
  x.type = "button"; x.className = "grocery-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.text}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(check, text, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "grocery-empty";
  const g = document.createElement("div"); g.className = "grocery-empty-glyph"; g.textContent = "🧺";
  const t = document.createElement("div"); t.className = "grocery-empty-title"; t.textContent = "The list is empty";
  const h = document.createElement("div"); h.className = "grocery-empty-hint";
  h.textContent = "Add what you need below, or type /grocery bread from any chat.";
  e.append(g, t, h); return e;
}

// The one add core both verbs share; splits on commas so "milk, eggs, bread"
// files three items in one go.
function addItems(args, ctx, verb) {
  const raw = (args || "").trim();
  if (!raw) return ctx.reply({ text: `Usage: ${verb} <item> — e.g. ${verb} oat milk` });
  const parts = raw.split(",").map((p) => p.trim()).filter(Boolean).slice(0, 20);
  for (const p of parts) ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text: p });
  const msg = parts.length === 1 ? `Added “${parts[0]}”.` : `Added ${parts.length.toLocaleString()} items.`;
  ctx.reply({ text: msg, short: parts.length === 1 ? `added ${parts[0]}` : `added ${parts.length} items` });
}
