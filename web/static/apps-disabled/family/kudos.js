// kudos.js — the family appreciation wall. Give someone kudos ("To Dad — thanks
// for the lift to practice") and anyone can add a ❤️ to it. Add it to the family
// group and it reads as a companion: an Interface view (the wall of cards) and a
// Chat view (each kudos as it's given) folded from the one shared log.
//
// Reference member app — see DESIGN.md for the shared design system this and
// every sibling embed verbatim (the core CSS block, prefixed per app).
import { defineApp, namespace, addItem, updateItem } from "../apps.js";

const N = namespace("kudos");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const heartCount = (h) => (h && typeof h === "object" ? Object.keys(h).length : 0);

export const app = defineApp({
  name: "kudos",
  title: "Kudos Wall",
  glyph: "🌟",
  places: ["you", "chat"],
  initialState: () => ({ items: [] }),

  // Event keys are plain string literals so the static linter can see them;
  // handlers use ctx.ev(...) so the two never drift. Every key is prefixed with
  // the app name — hard rule 2.
  events: {
    // A kudos: who it's `to`, the message, and `by` (from e.name — never set on
    // emit). Starts with no hearts.
    "kudos.add": (s, e) =>
      e.id && typeof e.to === "string" && e.to.trim() && typeof e.text === "string" && e.text.trim()
        ? { items: addItem(s.items, { id: e.id, to: e.to.trim().slice(0, 60), text: e.text.trim().slice(0, 240), by: e.name || "Someone", ts: e.ts || 0, hearts: {} }) }
        : s,
    // Toggle the sender's own heart. hearts is a map uid→1; keyed by e.uid so
    // each member counts once. Never mutate — rebuild the map.
    "kudos.heart": (s, e) => {
      if (!e.id || !e.uid) return s;
      const it = (s.items || []).find((i) => i.id === e.id);
      if (!it) return s;
      const hearts = { ...(it.hearts || {}) };
      if (hearts[e.uid]) delete hearts[e.uid];
      else hearts[e.uid] = 1;
      return { items: updateItem(s.items, e.id, { hearts }) };
    },
  },

  commands: {
    "/kudos": { desc: "Give someone kudos", args: "<name>: <message>", run: (a, ctx) => kudosCmd(a, ctx) },
  },
  defaultCommand: "/kudos",
  composerPlaceholder: "Give someone kudos…",

  // Companion: a kudos reads as an action line in chat; hearts stay quiet.
  chatMessage(e) {
    if (e.type === N.ev("add") && e.to && e.text) return { text: `gave ${e.to} kudos: ${e.text}`, action: true };
    return null;
  },

  styles: `
/* ── family design system · core (keep in sync across the pack) ── */
.kudos-app { display:flex; flex-direction:column; height:100%; min-height:0;
  background:var(--bg); color:var(--ink);
  font-family:var(--font-display, -apple-system, system-ui, sans-serif); }
.kudos-hero { display:flex; align-items:center; gap:12px; padding:16px 18px 13px;
  border-bottom:1px solid var(--border); position:sticky; top:0; z-index:3;
  background:color-mix(in srgb, var(--bg) 88%, transparent);
  backdrop-filter:saturate(1.4) blur(8px); }
.kudos-hero-glyph { font-size:26px; line-height:1; flex:0 0 auto; }
.kudos-hero-txt { flex:1; min-width:0; }
.kudos-hero-title { font-size:17px; font-weight:650; letter-spacing:-0.01em; margin:0;
  white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.kudos-hero-sub { font-size:12.5px; font-weight:600; color:var(--muted); margin-top:2px;
  font-variant-numeric:tabular-nums; }
.kudos-scroll { flex:1; min-height:0; overflow-y:auto; -webkit-overflow-scrolling:touch;
  padding:14px 14px 24px; display:flex; flex-direction:column; gap:10px; }
.kudos-bar { display:flex; gap:8px; padding:12px 14px calc(12px + env(safe-area-inset-bottom));
  border-top:1px solid var(--border); background:var(--panel); position:sticky; bottom:0; z-index:2; }
.kudos-field { flex:1; min-width:0; padding:12px 14px; font-size:15px;
  border:1px solid var(--border); border-radius:12px; background:var(--bg); color:var(--ink); }
.kudos-field::placeholder { color:var(--muted); }
.kudos-btn { flex:0 0 auto; min-height:44px; padding:0 16px; font-size:15px; font-weight:650;
  border:none; border-radius:12px; background:var(--accent); color:var(--accent-ink);
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; justify-content:center;
  gap:6px; transition:transform .12s ease, filter .12s ease; }
.kudos-btn:hover { filter:brightness(1.05); }
.kudos-btn:active { transform:scale(.97); }
.kudos-btn.ghost { background:var(--bubble-them); color:var(--ink); }
.kudos-btn.icon { min-width:44px; padding:0; font-size:18px; }
.kudos-btn:disabled { opacity:.45; cursor:default; }
.kudos-card { background:var(--panel); border:1px solid var(--border); border-radius:16px;
  padding:14px; box-shadow:var(--shadow); }
.kudos-row { display:flex; align-items:center; gap:12px; }
.kudos-chip { display:inline-flex; align-items:center; gap:5px; padding:4px 10px; border-radius:999px;
  background:var(--bubble-them); color:var(--muted); font-size:12px; font-weight:650;
  font-variant-numeric:tabular-nums; }
.kudos-empty { margin:auto; text-align:center; color:var(--muted); display:flex; flex-direction:column;
  align-items:center; gap:8px; padding:48px 24px; }
.kudos-empty-glyph { font-size:44px; line-height:1; }
.kudos-empty-title { font-size:15px; font-weight:650; color:var(--ink); }
.kudos-empty-hint { font-size:13px; max-width:26ch; }
.kudos-app :focus-visible { outline:2px solid var(--accent); outline-offset:2px; border-radius:8px; }
@media (prefers-reduced-motion: reduce) {
  .kudos-app *, .kudos-app *::before, .kudos-app *::after {
    animation-duration:.001ms !important; transition-duration:.001ms !important; } }

/* ── app-specific ── */
.kudos-item { display:flex; flex-direction:column; gap:8px; }
.kudos-to { font-size:15px; font-weight:700; letter-spacing:-0.01em; display:flex; align-items:center; gap:6px; }
.kudos-msg { font-size:15px; line-height:1.4; overflow-wrap:anywhere; }
.kudos-foot { display:flex; align-items:center; gap:12px; }
.kudos-from { flex:1; min-width:0; font-size:12px; color:var(--muted); }
.kudos-heart { flex:0 0 auto; min-height:36px; padding:6px 12px; border-radius:999px;
  border:1px solid var(--border); background:var(--bg); color:var(--muted); font-size:13px; font-weight:700;
  cursor:var(--ui-cursor, pointer); display:inline-flex; align-items:center; gap:6px;
  font-variant-numeric:tabular-nums; transition:transform .12s ease; }
.kudos-heart:active { transform:scale(.94); }
.kudos-heart[aria-pressed="true"] { background:color-mix(in srgb, var(--danger) 16%, transparent);
  border-color:var(--danger); color:var(--ink); }
`,

  render(state, el, ctx) {
    const items = [...((state && state.items) || [])].sort((a, b) => b.ts - a.ts);
    const totalHearts = items.reduce((n, i) => n + heartCount(i.hearts), 0);

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "kudos-app";

    // Hero
    const hero = document.createElement("header"); hero.className = "kudos-hero";
    const hg = document.createElement("span"); hg.className = "kudos-hero-glyph"; hg.textContent = "🌟";
    const htxt = document.createElement("div"); htxt.className = "kudos-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "kudos-hero-title"; h1.textContent = "Kudos Wall";
    const sub = document.createElement("div"); sub.className = "kudos-hero-sub";
    sub.textContent = items.length
      ? `${plural(items.length, "kudos", "kudos")} given · ${plural(totalHearts, "heart", "hearts")}`
      : "Say something kind below";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    // Scroll body — newest first
    const scroll = document.createElement("div"); scroll.className = "kudos-scroll";

    if (!items.length) {
      const e = document.createElement("div"); e.className = "kudos-empty";
      const g = document.createElement("div"); g.className = "kudos-empty-glyph"; g.textContent = "🌟";
      const t = document.createElement("div"); t.className = "kudos-empty-title"; t.textContent = "No kudos yet";
      const h = document.createElement("div"); h.className = "kudos-empty-hint";
      h.textContent = "Give the first one below, or type /kudos Mum: thanks for dinner from any chat.";
      e.append(g, t, h); scroll.appendChild(e);
    } else {
      for (const it of items) scroll.appendChild(kudosCard(it, ctx));
    }
    root.appendChild(scroll);

    // Composer: a "To" field + a message field. NO <form> submission: the
    // sandbox has no allow-forms, so a real submit logs "Blocked form submission"
    // even when preventDefault'd. Plain container + type="button" + Enter keydown.
    const bar = document.createElement("div"); bar.className = "kudos-bar";
    const to = document.createElement("input"); to.className = "kudos-field";
    to.placeholder = "To…"; to.setAttribute("aria-label", "Who the kudos is for"); to.autocomplete = "off";
    to.style.flex = "0 0 34%";
    const msg = document.createElement("input"); msg.className = "kudos-field";
    msg.placeholder = "Say something kind…"; msg.setAttribute("aria-label", "Your kudos message"); msg.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "kudos-btn"; addBtn.textContent = "Give";
    const submit = () => {
      const toV = to.value.trim(), msgV = msg.value.trim();
      if (!toV || !msgV) return;
      ctx.emit({ type: ctx.ev("add"), id: ctx.id(), to: toV, text: msgV });
      to.value = ""; msg.value = ""; to.focus();
    };
    addBtn.onclick = submit;
    const onEnter = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } };
    to.addEventListener("keydown", onEnter);
    msg.addEventListener("keydown", onEnter);
    bar.append(to, msg, addBtn);
    root.appendChild(bar);
    el.appendChild(root);
  },
});

function kudosCard(it, ctx) {
  const card = document.createElement("div"); card.className = "kudos-card kudos-item";
  const to = document.createElement("div"); to.className = "kudos-to";
  const star = document.createElement("span"); star.textContent = "🌟"; star.setAttribute("aria-hidden", "true");
  const toName = document.createElement("span"); toName.textContent = `To ${it.to}`;
  to.append(star, toName);
  const msg = document.createElement("div"); msg.className = "kudos-msg"; msg.textContent = it.text;
  const foot = document.createElement("div"); foot.className = "kudos-foot";
  const from = document.createElement("div"); from.className = "kudos-from"; from.textContent = `— from ${it.by}`;
  const n = heartCount(it.hearts);
  const mine = !!(it.hearts && ctx.me && it.hearts[ctx.me]);
  const heart = document.createElement("button");
  heart.type = "button"; heart.className = "kudos-heart";
  heart.setAttribute("aria-pressed", mine ? "true" : "false");
  heart.setAttribute("aria-label", mine ? `Remove your heart · ${n} total` : `Add a heart · ${n} total`);
  const glyph = document.createElement("span"); glyph.textContent = mine ? "❤️" : "🤍"; glyph.setAttribute("aria-hidden", "true");
  const count = document.createElement("span"); count.textContent = n.toLocaleString();
  heart.append(glyph, count);
  heart.onclick = () => ctx.emit({ type: ctx.ev("heart"), id: it.id });
  foot.append(from, heart);
  card.append(to, msg, foot);
  return card;
}

function kudosCmd(args, ctx) {
  const raw = (args || "").trim();
  const idx = raw.indexOf(":");
  const to = idx >= 0 ? raw.slice(0, idx).trim() : "";
  const text = idx >= 0 ? raw.slice(idx + 1).trim() : "";
  if (!to || !text) return ctx.reply({ text: "Usage: /kudos <name>: <message> — e.g. /kudos Dad: thanks for the ride" });
  ctx.emit({ type: ctx.ev("add"), id: ctx.id(), to, text });
  ctx.reply({ text: `🌟 Kudos to ${to} sent.`, short: `gave ${to} kudos` });
}
