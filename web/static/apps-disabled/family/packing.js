// packing.js — a shared trip packing list with a countdown. Add it to the chat
// for whoever's travelling: set the trip name + date once, and the card up top
// counts down the days while everyone ticks off what they've packed. Items fold
// from the thread's encrypted log, so a tick on one phone shows on the others.
// Companion shape: /pack passport from any chat adds an item, and each add
// narrates as an action line in the Chat view.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, updateItem, removeItem, partitionByGrace, DONE_GRACE_MS } from "../apps.js";

const N = namespace("packing");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Whole-day countdown from local midnight to local midnight, derived in render
// from the clock (never in a fold). Returns { days, label } where days<0 means
// the trip is already under way.
function countdown(dateMs, now) {
  const startOf = (t) => { const d = new Date(t); return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime(); };
  const days = Math.round((startOf(dateMs) - startOf(now)) / 86400000);
  let label;
  if (days > 0) label = `in ${plural(days, "day", "days")}`;
  else if (days === 0) label = "today! 🎉";
  else label = "under way";
  return { days, label };
}

export const app = defineApp({
  name: "packing",
  title: "Packing",
  glyph: "🧳",
  places: ["you", "chat"],
  initialState: () => ({ items: [], trip: null }),

  events: {
    "packing.add": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { ...s, items: addItem(s.items, { id: e.id, text: e.text.trim().slice(0, 120), done: false, doneAt: 0, by: e.name || "" }) }
        : s,
    "packing.check": (s, e) => ({ ...s, items: updateItem(s.items, e.id, { done: true, doneAt: e.ts || 0 }) }),
    "packing.uncheck": (s, e) => ({ ...s, items: updateItem(s.items, e.id, { done: false, doneAt: 0 }) }),
    "packing.remove": (s, e) => ({ ...s, items: removeItem(s.items, e.id) }),
    // Set/replace the trip. date is epoch ms (a day), converted from the date
    // input by the composer before emit — the reducer just stores the number.
    "packing.trip": (s, e) =>
      typeof e.name === "string" && e.name.trim() && Number.isFinite(Number(e.date))
        ? { ...s, trip: { name: e.name.trim().slice(0, 80), date: Number(e.date) } }
        : s,
  },

  commands: {
    "/pack": { desc: "Add to the packing list", args: "<item>", run: (a, ctx) => addItems(a, ctx) },
  },
  composerPlaceholder: "Add something to pack…",

  chatMessage(e) {
    if (e.type === N.ev("add") && e.text) return { text: `added ${e.text} to pack`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.packing-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.packing-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.packing-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.packing-hero-txt { flex:1; min-width:0; }
.packing-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.packing-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.packing-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.packing-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.packing-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.packing-field::placeholder { color:var(--muted); }
.packing-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.packing-btn:hover { filter:brightness(1.05); }
.packing-btn:active { transform:scale(.97); }
.packing-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.packing-btn.icon { min-width:44px; padding:0; font-size:18px; }
.packing-btn:disabled { opacity:.45; cursor:default; }
.packing-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.packing-row { display:flex; align-items:center; gap:12px; }
.packing-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.packing-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.packing-empty-glyph { font-size:44px; line-height:1; }
.packing-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.packing-empty-hint { font-size:13px; max-width:26ch; }
.packing-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .packing-app *, .packing-app *::before, .packing-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.packing-trip { display:flex; flex-direction:column; gap:6px; }
.packing-trip-top { display:flex; align-items:flex-start; gap:12px; }
.packing-trip-name { flex:1; min-width:0; font-size:15px; font-weight:700; overflow-wrap:anywhere; }
.packing-trip-count { font-size:30px; font-weight:750; letter-spacing:-0.02em;
  font-variant-numeric:tabular-nums; }
.packing-trip-when { font-size:12.5px; font-weight:600; color:var(--muted); }
.packing-edit { flex:0 0 auto; background:none; border:none; color:var(--link); font-size:13px;
  font-weight:650; padding:6px 8px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.packing-trip-form { display:flex; flex-direction:column; gap:8px; }
.packing-trip-form .packing-field { flex:1 1 auto; }
.packing-trip-form-row { display:flex; gap:8px; }
.packing-item { padding:6px 4px; border-bottom:1px solid var(--border); }
.packing-check { flex:0 0 auto; width:26px; height:26px; border-radius:999px; border:2px solid var(--border);
  background:var(--bg); display:grid; place-items:center; font-size:15px; cursor:var(--ui-cursor, pointer);
  transition:transform .15s ease, background .15s ease, border-color .15s ease; padding:0; }
.packing-check[aria-pressed="true"] { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
.packing-check:active { transform:scale(.88); }
.packing-text { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.packing-by { color:var(--muted); font-size:11.5px; margin-left:6px; }
.packing-item.done .packing-text { color:var(--muted); text-decoration:line-through; }
.packing-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:8px; min-width:36px; min-height:36px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.packing-x:hover { color:var(--danger); }
.packing-section { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:6px 4px 0; }
`,

  render(state, el, ctx) {
    let editing = false; // transient: show the trip form even when a trip is set

    const paint = () => {
      const st = ctx.getState() || state || { items: [], trip: null };
      const all = st.items || [];
      const trip = st.trip || null;
      const now = Date.now();
      // (items, doneAtOf, now, graceMs) → {active, grace, archived}; not-packed
      // and still-lingering show together, settled items tuck into "Packed".
      const { active: notPacked, grace, archived } = partitionByGrace(all, (i) => i.doneAt, now, DONE_GRACE_MS);
      const active = notPacked.concat(grace);
      const packed = archived;
      const doneCount = all.filter((i) => i.done).length;
      const cd = trip ? countdown(trip.date, now) : null;

      const scrollTop = el.querySelector(".packing-scroll")?.scrollTop || 0;
      el.replaceChildren();

      const root = document.createElement("div"); root.className = "packing-app";

      const hero = document.createElement("header"); hero.className = "packing-hero";
      const hg = document.createElement("span"); hg.className = "packing-hero-glyph"; hg.textContent = "🧳";
      const htxt = document.createElement("div"); htxt.className = "packing-hero-txt";
      const h1 = document.createElement("h1"); h1.className = "packing-hero-title"; h1.textContent = "Packing";
      const sub = document.createElement("div"); sub.className = "packing-hero-sub";
      if (trip) sub.textContent = `${trip.name} · ${cd.label} · ${doneCount.toLocaleString()} packed / ${all.length.toLocaleString()}`;
      else sub.textContent = all.length ? `${plural(active.length, "thing", "things")} to pack` : "Plan a trip and pack for it";
      htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

      const scroll = document.createElement("div"); scroll.className = "packing-scroll";

      // Trip card — the form when there's no trip (or Edit is tapped), else the
      // name + big countdown.
      const tripCard = document.createElement("div"); tripCard.className = "packing-card packing-trip";
      if (!trip || editing) {
        tripCard.appendChild(tripForm(trip, ctx, () => { editing = false; paint(); }));
      } else {
        const top = document.createElement("div"); top.className = "packing-trip-top";
        const nm = document.createElement("div"); nm.className = "packing-trip-name"; nm.textContent = trip.name;
        const edit = document.createElement("button"); edit.type = "button"; edit.className = "packing-edit";
        edit.textContent = "Edit"; edit.setAttribute("aria-label", "Edit trip name and date");
        edit.onclick = () => { editing = true; paint(); };
        top.append(nm, edit);
        const big = document.createElement("div"); big.className = "packing-trip-count"; big.textContent = cd.label;
        const when = document.createElement("div"); when.className = "packing-trip-when";
        when.textContent = new Date(trip.date).toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric", year: "numeric" });
        tripCard.append(top, big, when);
      }
      scroll.appendChild(tripCard);

      if (!all.length) {
        scroll.appendChild(emptyState());
      } else {
        const list = document.createElement("div"); list.className = "packing-card";
        if (!active.length) {
          const p = document.createElement("div"); p.className = "packing-empty-hint";
          p.style.padding = "6px 4px"; p.textContent = "All packed — safe travels 🎉";
          list.appendChild(p);
        }
        for (const it of active) list.appendChild(itemRow(it, ctx));
        scroll.appendChild(list);

        if (packed.length) {
          const sec = document.createElement("div"); sec.className = "packing-section";
          sec.textContent = `Packed · ${packed.length.toLocaleString()}`;
          scroll.appendChild(sec);
          const pc = document.createElement("div"); pc.className = "packing-card";
          for (const it of packed) pc.appendChild(itemRow(it, ctx));
          scroll.appendChild(pc);
        }
      }
      scroll.scrollTop = scrollTop;
      root.appendChild(scroll);

      // NO <form> submission (sandbox has no allow-forms); plain container +
      // type="button" + Enter via keydown.
      const form = document.createElement("div"); form.className = "packing-bar";
      const input = document.createElement("input"); input.className = "packing-field";
      input.placeholder = "Add something to pack…"; input.setAttribute("aria-label", "Add a packing item"); input.autocomplete = "off";
      const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "packing-btn"; addBtn.textContent = "Add";
      const submit = () => {
        const text = input.value.trim();
        if (!text) return;
        ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text });
        input.value = ""; input.focus();
      };
      addBtn.onclick = submit;
      input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
      form.append(input, addBtn);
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

// Trip form: name + date. onSet is called after a successful emit so the caller
// can drop out of edit mode.
function tripForm(trip, ctx, onSet) {
  // NO <form> submission (sandbox has no allow-forms); plain container +
  // type="button" + Enter via keydown on each field.
  const wrap = document.createElement("div"); wrap.className = "packing-trip-form";
  const name = document.createElement("input"); name.className = "packing-field";
  name.placeholder = "Trip name (e.g. Cornwall)"; name.setAttribute("aria-label", "Trip name");
  name.autocomplete = "off"; if (trip) name.value = trip.name;
  const rowEl = document.createElement("div"); rowEl.className = "packing-trip-form-row";
  const date = document.createElement("input"); date.className = "packing-field"; date.type = "date";
  date.setAttribute("aria-label", "Trip date");
  if (trip) { const d = new Date(trip.date); const iso = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`; date.value = iso; }
  const set = document.createElement("button"); set.type = "button"; set.className = "packing-btn"; set.textContent = "Set";
  const submit = () => {
    const nm = name.value.trim(); const dv = date.value;
    if (!nm || !dv) return;
    // Convert the date input (yyyy-mm-dd) to epoch ms at local midnight, and
    // put the NUMBER on the event — the reducer only stores it.
    const parts = dv.split("-").map(Number);
    const ms = new Date(parts[0], parts[1] - 1, parts[2]).getTime();
    ctx.emit({ type: ctx.ev("trip"), name: nm, date: ms });
    onSet();
  };
  set.onclick = submit;
  const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
  name.addEventListener("keydown", onEnter);
  date.addEventListener("keydown", onEnter);
  rowEl.append(date, set);
  wrap.append(name, rowEl);
  return wrap;
}

function itemRow(it, ctx) {
  const row = document.createElement("div");
  row.className = "packing-row packing-item" + (it.done ? " done" : "");
  const check = document.createElement("button");
  check.type = "button"; check.className = "packing-check";
  check.setAttribute("aria-pressed", it.done ? "true" : "false");
  check.setAttribute("aria-label", it.done ? `Mark ${it.text} not packed` : `Mark ${it.text} packed`);
  check.textContent = it.done ? "✓" : "";
  check.onclick = () => ctx.emit({ type: ctx.ev(it.done ? "uncheck" : "check"), id: it.id });
  const text = document.createElement("span"); text.className = "packing-text"; text.textContent = it.text;
  if (it.by) { const by = document.createElement("span"); by.className = "packing-by"; by.textContent = "· " + it.by; text.appendChild(by); }
  const x = document.createElement("button");
  x.type = "button"; x.className = "packing-x"; x.textContent = "×"; x.setAttribute("aria-label", `Remove ${it.text}`);
  x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
  row.append(check, text, x);
  return row;
}

function emptyState() {
  const e = document.createElement("div"); e.className = "packing-empty";
  const g = document.createElement("div"); g.className = "packing-empty-glyph"; g.textContent = "🧳";
  const t = document.createElement("div"); t.className = "packing-empty-title"; t.textContent = "Nothing to pack yet";
  const h = document.createElement("div"); h.className = "packing-empty-hint";
  h.textContent = "Add what you need below, or type /pack passport from any chat.";
  e.append(g, t, h); return e;
}

// "/pack <item>" — splits on commas so "socks, charger, book" files three.
function addItems(args, ctx) {
  const raw = (args || "").trim();
  if (!raw) return ctx.reply({ text: "Usage: /pack <item> — e.g. /pack passport" });
  const parts = raw.split(",").map((p) => p.trim()).filter(Boolean).slice(0, 20);
  for (const p of parts) ctx.emit({ type: ctx.ev("add"), id: ctx.id(), text: p });
  const msg = parts.length === 1 ? `Added “${parts[0]}”.` : `Added ${parts.length.toLocaleString()} items.`;
  ctx.reply({ text: msg, short: parts.length === 1 ? `packing ${parts[0]}` : `packing ${parts.length} items` });
}
