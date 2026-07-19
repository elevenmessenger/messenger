// gratitude.js — the family "rose, bud & thorn" jar. Each person drops a daily
// high (🌹 rose), something they're looking forward to (🌱 bud), and a low
// (🥀 thorn). Add it to the family group chat and it reads as a warm shared
// journal — a companion app, so the thread offers a Chat view (every drop as a
// bubble) and an Interface view (grouped by day). A gentle dinner-time ritual.
//
// Reference member app — embeds the shared family design system (DESIGN.md).
import { defineApp, namespace, addItem, removeItem } from "../apps.js";

const N = namespace("gratitude");
const KINDS = {
  rose: { glyph: "🌹", label: "Rose", hint: "a high point today" },
  bud: { glyph: "🌱", label: "Bud", hint: "something you're looking forward to" },
  thorn: { glyph: "🥀", label: "Thorn", hint: "something hard" },
};
const dayKey = (ts) => { const d = new Date(ts); return `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`; };
const dayLabel = (ts) => {
  const d = new Date(ts), t = new Date();
  const same = (a, b) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (same(d, t)) return "Today";
  if (same(d, y)) return "Yesterday";
  return d.toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
};

export const app = defineApp({
  name: "gratitude",
  title: "Rose · Bud · Thorn",
  glyph: "🌹",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  events: {
    "gratitude.drop": (s, e) =>
      e.id && KINDS[e.kind] && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, kind: e.kind, text: e.text.trim().slice(0, 280), by: e.name || "Someone", ts: e.ts || 0 }) }
        : s,
    "gratitude.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },

  commands: {
    "/rose": { desc: "Share a high point", args: "<something good>", run: (a, ctx) => drop("rose", a, ctx) },
    "/bud": { desc: "Share what you're looking forward to", args: "<something coming>", run: (a, ctx) => drop("bud", a, ctx) },
    "/thorn": { desc: "Share something hard", args: "<something tough>", run: (a, ctx) => drop("thorn", a, ctx) },
  },

  // Companion: every drop reads as a bubble in the Chat view.
  chatMessage(e) {
    if (e.type !== N.ev("drop") || !KINDS[e.kind]) return null;
    return { text: `${KINDS[e.kind].glyph} ${KINDS[e.kind].label}: ${e.text}` };
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.gratitude-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.gratitude-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.gratitude-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.gratitude-hero-txt { flex:1; min-width:0; }
.gratitude-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.gratitude-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.gratitude-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.gratitude-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.gratitude-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.gratitude-field::placeholder { color:var(--muted); }
.gratitude-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.gratitude-btn:hover { filter:brightness(1.05); }
.gratitude-btn:active { transform:scale(.97); }
.gratitude-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.gratitude-btn.icon { min-width:44px; padding:0; font-size:18px; }
.gratitude-btn:disabled { opacity:.45; cursor:default; }
.gratitude-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.gratitude-row { display:flex; align-items:center; gap:12px; }
.gratitude-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.gratitude-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.gratitude-empty-glyph { font-size:44px; line-height:1; }
.gratitude-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.gratitude-empty-hint { font-size:13px; max-width:26ch; }
.gratitude-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .gratitude-app *, .gratitude-app *::before, .gratitude-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.gratitude-picker { display:flex; gap:8px; margin-bottom:2px; }
.gratitude-kind { flex:1; min-height:44px; border:1px solid var(--border); border-radius:12px;
  background:var(--bg); color:var(--ink); font-size:14px; font-weight:600; cursor:var(--ui-cursor, pointer);
  display:flex; align-items:center; justify-content:center; gap:6px; transition:transform .12s ease; }
.gratitude-kind[aria-pressed="true"] { background:var(--accent); color:var(--accent-ink); border-color:var(--accent); }
.gratitude-kind:active { transform:scale(.97); }
.gratitude-day { font-size:11.5px; font-weight:700; letter-spacing:.04em; text-transform:uppercase;
  color:var(--muted); margin:8px 4px 2px; }
.gratitude-entry { display:flex; gap:11px; padding:4px 2px; }
.gratitude-entry-glyph { font-size:20px; line-height:1.3; flex:0 0 auto; }
.gratitude-entry-body { flex:1; min-width:0; }
.gratitude-entry-text { font-size:15px; overflow-wrap:anywhere; }
.gratitude-entry-meta { font-size:11.5px; color:var(--muted); margin-top:1px; }
.gratitude-entry-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:16px;
  min-width:34px; min-height:34px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.gratitude-entry-x:hover { color:var(--danger); }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])].sort((a, b) => b.ts - a.ts);
    let kind = KINDS[app._draft] ? app._draft : "rose"; // module-level transient draft

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "gratitude-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "gratitude-hero";
    const hg = document.createElement("span"); hg.className = "gratitude-hero-glyph"; hg.textContent = "🌹";
    const htxt = document.createElement("div"); htxt.className = "gratitude-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "gratitude-hero-title"; h1.textContent = "Rose · Bud · Thorn";
    const sub = document.createElement("div"); sub.className = "gratitude-hero-sub";
    const todayCount = items.filter((i) => dayKey(i.ts) === dayKey(Date.now())).length;
    sub.textContent = todayCount ? `${todayCount.toLocaleString()} shared today` : "Share your day with the family";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — entries grouped by day
    const scroll = document.createElement("div"); scroll.className = "gratitude-scroll";
    if (!items.length) {
      const e = document.createElement("div"); e.className = "gratitude-empty";
      const g = document.createElement("div"); g.className = "gratitude-empty-glyph"; g.textContent = "🌼";
      const t = document.createElement("div"); t.className = "gratitude-empty-title"; t.textContent = "The jar is empty";
      const h = document.createElement("div"); h.className = "gratitude-empty-hint";
      h.textContent = "Pick a rose, bud or thorn and share the first one below.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      let lastDay = null;
      for (const it of items) {
        const dk = dayKey(it.ts);
        if (dk !== lastDay) {
          lastDay = dk;
          const d = document.createElement("div"); d.className = "gratitude-day"; d.textContent = dayLabel(it.ts);
          scroll.appendChild(d);
        }
        const card = document.createElement("div"); card.className = "gratitude-card gratitude-entry";
        const eg = document.createElement("span"); eg.className = "gratitude-entry-glyph";
        eg.textContent = (KINDS[it.kind] || KINDS.rose).glyph;
        const body = document.createElement("div"); body.className = "gratitude-entry-body";
        const txt = document.createElement("div"); txt.className = "gratitude-entry-text"; txt.textContent = it.text;
        const meta = document.createElement("div"); meta.className = "gratitude-entry-meta";
        meta.textContent = `${it.by} · ${new Date(it.ts).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" })}`;
        body.append(txt, meta);
        const x = document.createElement("button"); x.type = "button"; x.className = "gratitude-entry-x";
        x.textContent = "×"; x.setAttribute("aria-label", "Remove this entry");
        x.onclick = () => ctx.emit({ type: ctx.ev("remove"), id: it.id });
        card.append(eg, body, x);
        scroll.appendChild(card);
      }
    }
    root.appendChild(scroll);

    // Composer: kind picker + text field
    const barWrap = document.createElement("div");
    barWrap.style.borderTop = "1px solid var(--border)"; barWrap.style.background = "var(--panel)";
    barWrap.style.position = "sticky"; barWrap.style.bottom = "0"; barWrap.style.zIndex = "2";
    const picker = document.createElement("div"); picker.className = "gratitude-picker";
    picker.style.padding = "10px 14px 0";
    const setKind = (k) => { app._draft = k; kind = k; [...picker.children].forEach((b) => b.setAttribute("aria-pressed", b.dataset.k === k ? "true" : "false")); };
    for (const [k, meta] of Object.entries(KINDS)) {
      const b = document.createElement("button"); b.type = "button"; b.className = "gratitude-kind"; b.dataset.k = k;
      b.setAttribute("aria-pressed", k === kind ? "true" : "false");
      b.setAttribute("aria-label", `${meta.label} — ${meta.hint}`);
      const g2 = document.createElement("span"); g2.textContent = meta.glyph;
      const l = document.createElement("span"); l.textContent = meta.label;
      b.append(g2, l); b.onclick = () => setKind(k);
      picker.appendChild(b);
    }
    // NO <form> submission (sandbox has no allow-forms — a real submit logs an
    // error even when preventDefault'd). Plain container + button + Enter key.
    const bar = document.createElement("div"); bar.className = "gratitude-bar";
    const input = document.createElement("input"); input.className = "gratitude-field";
    input.placeholder = KINDS[kind].hint + "…"; input.setAttribute("aria-label", "What you'd like to share"); input.autocomplete = "off";
    const send = document.createElement("button"); send.type = "button"; send.className = "gratitude-btn"; send.textContent = "Share";
    const submit = () => {
      const text = input.value.trim();
      if (!text) return;
      ctx.emit({ type: ctx.ev("drop"), id: ctx.id(), kind, text });
      input.value = ""; input.focus();
    };
    send.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    bar.append(input, send);
    barWrap.append(picker, bar);
    root.appendChild(barWrap);
    el.appendChild(root);
  },
});

function drop(kind, args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: `Usage: /${kind} <a few words> — e.g. /${kind} ${kind === "thorn" ? "hard maths test" : "sunny walk after school"}` });
  ctx.emit({ type: ctx.ev("drop"), id: ctx.id(), kind, text });
  const m = KINDS[kind];
  ctx.reply({ text: `${m.glyph} Shared your ${m.label.toLowerCase()}.`, short: `shared a ${kind}` });
}
