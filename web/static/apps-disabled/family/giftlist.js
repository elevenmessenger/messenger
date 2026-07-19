// giftlist.js — the family gift coordinator, and the reference for VIEWER-AWARE
// rendering (DESIGN.md § "Level 1: viewer-aware render"). Add it to your family
// group chat: ONE shared list everyone folds from the thread log. Two halves:
//
//   • Wishlists (shared, Level 0) — everyone adds what THEY want and sees what
//     everyone else wants. No secrets here; that's the point.
//   • Reservations (Level 1) — when you pick a gift for someone ("I'll get Sam
//     the socks"), it rides the same shared log, but each member's own render
//     REFUSES to draw the reservations aimed at THEM (`forUid === ctx.me`). So
//     Sam never sees what's being got for Sam, while the other givers do and
//     don't double-buy.
//
// The honest caveat, stated in the UI too: this is a COURTESY, not a vault.
// Every member's device still decrypts the whole state — hiding a reservation
// from the recipient is a render choice, defeatable by anyone who inspects the
// fold. It's exactly right for a cooperative family (it stops the accidental
// spoiler); it is NOT protection against a determined recipient. When the
// recipient is the adversary you need cryptographic sealing or a bot, not this
// (docs/member-apps.md — no per-member secrecy inside a shared thread).
//
// No `chatMessage` for reservations: a companion Chat line is ONE shared string,
// not viewer-aware, so it could leak a reservation to the recipient. Wishes are
// safe to narrate; reservations are render-only, never projected.
import { defineApp, namespace, addItem, updateItem, removeItem } from "../apps.js";
import { richTokens } from "../format.js";

const N = namespace("giftlist");
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// Render an idea/gift string with links as real <a> nodes (richTokens is pure +
// flat, so it's XSS-safe — never innerHTML).
function textNodes(text) {
  const frag = document.createDocumentFragment();
  for (const t of richTokens(text)) {
    if (t.href) {
      const a = document.createElement("a");
      a.href = t.href; a.textContent = t.text; a.target = "_blank"; a.rel = "noopener noreferrer";
      a.style.color = "var(--link)";
      frag.appendChild(a);
    } else frag.appendChild(document.createTextNode(t.text));
  }
  return frag;
}

export const app = defineApp({
  name: "giftlist",
  title: "Family Gifts",
  glyph: "🎁",
  // Shines in a shared family chat (one instance, everyone a member). A "you"
  // instance is a private wishlist with nobody to hide from — harmless.
  places: ["you", "chat"],
  initialState: () => ({ wishes: [], claims: [] }),

  // Data rides our own fields; the transport owns name/ts/uid (read, never set).
  // Ownership guards use e.uid so a stray event can't cancel someone else's
  // reservation — a courtesy guard, not a cryptographic one.
  events: {
    // A member's own wish. `uid`/`name` come from the transport = the author.
    "giftlist.wish": (s, e) =>
      e.id && typeof e.text === "string" && e.text.trim()
        ? { ...s, wishes: addItem(s.wishes, { id: e.id, uid: e.uid || "", name: e.name || "Someone", text: e.text.trim().slice(0, 200), ts: e.ts || 0 }) }
        : s,
    "giftlist.unwish": (s, e) => {
      const w = (s.wishes || []).find((x) => x.id === e.id);
      if (!w || (w.uid && e.uid && w.uid !== e.uid)) return s; // only your own wish
      return { ...s, wishes: removeItem(s.wishes, e.id), claims: (s.claims || []).filter((c) => c.wishId !== e.id) };
    },
    // A reservation FOR someone (forUid), BY the sender. gift is the text.
    "giftlist.claim": (s, e) =>
      e.id && typeof e.forUid === "string" && e.forUid && typeof e.gift === "string" && e.gift.trim()
        ? { ...s, claims: addItem(s.claims, {
            id: e.id,
            wishId: typeof e.wishId === "string" ? e.wishId : "",
            forUid: e.forUid,
            forName: typeof e.forName === "string" ? e.forName.slice(0, 60) : "",
            gift: e.gift.trim().slice(0, 200),
            by: e.uid || "", byName: e.name || "Someone", bought: false, ts: e.ts || 0,
          }) }
        : s,
    "giftlist.unclaim": (s, e) => {
      const c = (s.claims || []).find((x) => x.id === e.id);
      if (!c || (c.by && e.uid && c.by !== e.uid)) return s; // only the giver cancels
      return { ...s, claims: removeItem(s.claims, e.id) };
    },
    "giftlist.bought": (s, e) => {
      const c = (s.claims || []).find((x) => x.id === e.id);
      if (!c || (c.by && e.uid && c.by !== e.uid)) return s;
      return { ...s, claims: updateItem(s.claims, e.id, { bought: !!e.bought }) };
    },
  },

  commands: {
    "/wish": { desc: "Add something you'd like", args: "<thing>", run: (a, ctx) => addWish(a, ctx) },
  },
  defaultCommand: "/wish",
  composerPlaceholder: "Add something you'd like…",

  // Wishes are safe to narrate into a family chat; reservations are NEVER
  // projected (they'd leak to the recipient) — so this returns null for them.
  chatMessage(e) {
    if (e.type === N.ev("wish") && e.text) return { text: `added to their wishlist: ${e.text}`, action: true };
    return null;
  },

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
.giftlist-you { border-color:color-mix(in srgb, var(--accent) 40%, var(--border)); }
.giftlist-sectitle { font-size:12.5px; font-weight:700; letter-spacing:.02em; color:var(--ink);
  margin:10px 4px 2px; display:flex; align-items:center; gap:8px; }
.giftlist-sectitle .giftlist-sub { color:var(--muted); font-weight:600; }
.giftlist-note { font-size:12px; color:var(--muted); background:var(--bubble-them);
  border-radius:12px; padding:9px 11px; display:flex; gap:8px; align-items:flex-start; line-height:1.35; }
.giftlist-wish { padding:8px 4px; border-bottom:1px solid var(--border); }
.giftlist-wish:last-child { border-bottom:none; }
.giftlist-wtext { flex:1; min-width:0; font-size:15px; overflow-wrap:anywhere; }
.giftlist-wtext.taken { color:var(--muted); }
.giftlist-take { flex:0 0 auto; min-height:36px; padding:0 12px; font-size:13px; font-weight:650;
  border:1px solid var(--accent); border-radius:999px; background:transparent; color:var(--accent);
  cursor:var(--ui-cursor, pointer); }
.giftlist-take:hover { background:color-mix(in srgb, var(--accent) 12%, transparent); }
.giftlist-taken { display:flex; align-items:center; gap:8px; flex-wrap:wrap; }
.giftlist-gift { padding:8px 4px; border-bottom:1px solid var(--border); }
.giftlist-gift:last-child { border-bottom:none; }
.giftlist-x { flex:0 0 auto; background:none; border:none; color:var(--muted); font-size:18px; line-height:1;
  padding:6px; min-width:32px; min-height:32px; border-radius:8px; cursor:var(--ui-cursor, pointer); }
.giftlist-x:hover { color:var(--danger); }
.giftlist-surprise { display:flex; gap:6px; margin-top:8px; }
.giftlist-surprise input { flex:1; min-width:0; padding:9px 11px; font-size:14px;
  border:1px dashed var(--border); border-radius:10px; background:var(--bg); color:var(--ink); }
.giftlist-mine-badge { background:color-mix(in srgb, var(--accent) 16%, var(--bubble-them)); color:var(--ink); }
`,

  render(state, el, ctx) {
    const me = ctx.me;
    const s = ctx.getState() || state || { wishes: [], claims: [] };
    const wishes = s.wishes || [];
    const claims = s.claims || [];

    // The roster is derived from participation — the sandbox has no member list,
    // so anyone who's posted a wish (or been claimed for / by) is "known".
    const members = new Map();
    const see = (uid, name) => { if (uid) members.set(uid, name || members.get(uid) || "Someone"); };
    for (const w of wishes) see(w.uid, w.name);
    for (const c of claims) { see(c.forUid, c.forName); see(c.by, c.byName); }

    el.replaceChildren();
    const root = document.createElement("div"); root.className = "giftlist-app";

    // Hero — viewer-oriented, and careful never to count gifts FOR me.
    const iGive = claims.filter((c) => c.by === me).length;
    const hero = document.createElement("header"); hero.className = "giftlist-hero";
    const hg = document.createElement("span"); hg.className = "giftlist-hero-glyph"; hg.textContent = "🎁";
    const htxt = document.createElement("div"); htxt.className = "giftlist-hero-txt";
    const h1 = document.createElement("h1"); h1.className = "giftlist-hero-title"; h1.textContent = "Family Gifts";
    const sub = document.createElement("div"); sub.className = "giftlist-hero-sub";
    sub.textContent = wishes.length
      ? `${plural(wishes.length, "wish", "wishes")}${iGive ? ` · you're giving ${iGive.toLocaleString()}` : ""}`
      : "Add what you'd like — and see what to get everyone else";
    htxt.append(h1, sub); hero.append(hg, htxt); root.appendChild(hero);

    const scroll = document.createElement("div"); scroll.className = "giftlist-scroll";

    // 1) YOUR wishlist — plain wishes only. This section NEVER reads claims, so
    //    nothing reserved for you can leak into your own view by construction.
    const myWishes = wishes.filter((w) => w.uid === me);
    const youTitle = document.createElement("div"); youTitle.className = "giftlist-sectitle";
    const yt = document.createElement("span"); yt.textContent = "Your wishlist";
    const yc = document.createElement("span"); yc.className = "giftlist-sub"; yc.textContent = plural(myWishes.length, "wish", "wishes");
    youTitle.append(yt, yc); scroll.appendChild(youTitle);

    const youCard = document.createElement("div"); youCard.className = "giftlist-card giftlist-you";
    const note = document.createElement("div"); note.className = "giftlist-note";
    const eye = document.createElement("span"); eye.textContent = "🙈";
    const noteText = document.createElement("span");
    noteText.textContent = "Anything the family reserves for you is hidden on this screen — a courtesy to keep the surprise, not a lock. It's still on your device, so don't rely on it for a real secret.";
    note.append(eye, noteText); youCard.appendChild(note);
    if (!myWishes.length) {
      const hint = document.createElement("div"); hint.className = "giftlist-empty-hint";
      hint.style.padding = "8px 4px 2px"; hint.textContent = "Add something you'd like below, so the family knows what you'd love.";
      youCard.appendChild(hint);
    }
    for (const w of myWishes) {
      const row = document.createElement("div"); row.className = "giftlist-row giftlist-wish";
      const t = document.createElement("span"); t.className = "giftlist-wtext"; t.appendChild(textNodes(w.text));
      const x = document.createElement("button"); x.type = "button"; x.className = "giftlist-x";
      x.textContent = "×"; x.setAttribute("aria-label", `Remove your wish “${w.text}”`);
      x.onclick = () => ctx.emit({ type: ctx.ev("unwish"), id: w.id });
      row.append(t, x); youCard.appendChild(row);
    }
    scroll.appendChild(youCard);

    // 2) Everyone else — their wishes + reservations (shown BECAUSE forUid≠me).
    const others = [...members].filter(([uid]) => uid !== me);
    if (!others.length) {
      const hint = document.createElement("div"); hint.className = "giftlist-empty";
      const g = document.createElement("div"); g.className = "giftlist-empty-glyph"; g.textContent = "🎄";
      const tt = document.createElement("div"); tt.className = "giftlist-empty-title"; tt.textContent = "Nobody else yet";
      const hh = document.createElement("div"); hh.className = "giftlist-empty-hint";
      hh.textContent = "Once family members add their own wishes here, you'll see what to get them — reserve gifts without spoiling the surprise.";
      hint.append(g, tt, hh); scroll.appendChild(hint);
    }
    for (const [uid, name] of others) {
      const secTitle = document.createElement("div"); secTitle.className = "giftlist-sectitle";
      const nm = document.createElement("span"); nm.textContent = name;
      const forSub = document.createElement("span"); forSub.className = "giftlist-sub"; forSub.textContent = "— what to get them";
      secTitle.append(nm, forSub); scroll.appendChild(secTitle);

      const card = document.createElement("div"); card.className = "giftlist-card";
      const theirWishes = wishes.filter((w) => w.uid === uid);
      const claimsFor = claims.filter((c) => c.forUid === uid);

      if (!theirWishes.length && !claimsFor.length) {
        const hint = document.createElement("div"); hint.className = "giftlist-empty-hint";
        hint.style.padding = "6px 4px"; hint.textContent = `${name} hasn't added any wishes yet.`;
        card.appendChild(hint);
      }

      // Their wishes, each with reserve state.
      for (const w of theirWishes) {
        const claim = claimsFor.find((c) => c.wishId === w.id);
        const row = document.createElement("div"); row.className = "giftlist-row giftlist-wish";
        const t = document.createElement("span"); t.className = "giftlist-wtext" + (claim ? " taken" : "");
        t.appendChild(textNodes(w.text));
        row.appendChild(t);
        if (claim) row.appendChild(claimBadge(claim, me, ctx));
        else {
          const take = document.createElement("button"); take.type = "button"; take.className = "giftlist-take";
          take.textContent = "I'll get this"; take.setAttribute("aria-label", `Reserve “${w.text}” for ${name}`);
          take.onclick = () => ctx.emit({ type: ctx.ev("claim"), id: ctx.id(), wishId: w.id, forUid: uid, forName: name, gift: w.text });
          row.appendChild(take);
        }
        card.appendChild(row);
      }

      // Surprises for this member — reservations not tied to a wish.
      for (const c of claimsFor.filter((c) => !c.wishId)) {
        const row = document.createElement("div"); row.className = "giftlist-row giftlist-gift";
        const t = document.createElement("span"); t.className = "giftlist-wtext taken"; t.appendChild(textNodes(c.gift));
        row.append(t, claimBadge(c, me, ctx));
        card.appendChild(row);
      }

      // Add a surprise (free-form) for this member. NO <form> submission: the
      // sandbox has no allow-forms, so a real submit logs an error even when
      // preventDefault'd. Plain container + type="button" + Enter via keydown.
      const sform = document.createElement("div"); sform.className = "giftlist-surprise";
      const sin = document.createElement("input"); sin.placeholder = `A surprise for ${name}…`;
      sin.setAttribute("aria-label", `Add a surprise gift idea for ${name}`); sin.autocomplete = "off";
      const sbtn = document.createElement("button"); sbtn.type = "button"; sbtn.className = "giftlist-btn ghost"; sbtn.textContent = "Add";
      const submitSurprise = () => {
        const gift = sin.value.trim(); if (!gift) return;
        ctx.emit({ type: ctx.ev("claim"), id: ctx.id(), wishId: "", forUid: uid, forName: name, gift });
        sin.value = "";
      };
      sbtn.onclick = submitSurprise;
      sin.addEventListener("keydown", (ev) => { if (ev.key === "Enter" && !ev.shiftKey) { ev.preventDefault(); submitSurprise(); } });
      sform.append(sin, sbtn);
      card.appendChild(sform);
      scroll.appendChild(card);
    }
    root.appendChild(scroll);

    // Composer — adds to YOUR OWN wishlist. NO <form> submission (sandbox has no
    // allow-forms); plain container + type="button" + Enter via keydown.
    const form = document.createElement("div"); form.className = "giftlist-bar";
    const input = document.createElement("input"); input.className = "giftlist-field";
    input.placeholder = "Add something you'd like…"; input.setAttribute("aria-label", "Add to your wishlist"); input.autocomplete = "off";
    const addBtn = document.createElement("button"); addBtn.type = "button"; addBtn.className = "giftlist-btn"; addBtn.textContent = "Wish";
    const submit = () => {
      const text = input.value.trim(); if (!text) return;
      ctx.emit({ type: ctx.ev("wish"), id: ctx.id(), text });
      input.value = ""; input.focus();
    };
    addBtn.onclick = submit;
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); } });
    form.append(input, addBtn);
    root.appendChild(form);
    el.appendChild(root);
  },
});

// A reservation badge shown to everyone who ISN'T the recipient. If the current
// viewer is the giver, they get bought/cancel controls; otherwise it's read-only
// so givers can coordinate without stepping on each other.
function claimBadge(c, me, ctx) {
  const wrap = document.createElement("span"); wrap.className = "giftlist-taken";
  const chip = document.createElement("span"); chip.className = "giftlist-chip" + (c.by === me ? " giftlist-mine-badge" : "");
  chip.textContent = c.bought ? `✅ ${c.by === me ? "You" : c.byName} bought this` : `🎁 ${c.by === me ? "You're" : c.byName + " is"} getting this`;
  wrap.appendChild(chip);
  if (c.by === me) {
    const bought = document.createElement("button"); bought.type = "button"; bought.className = "giftlist-x";
    bought.style.fontSize = "15px"; bought.textContent = c.bought ? "↩︎" : "✓";
    bought.setAttribute("aria-label", c.bought ? "Mark not bought yet" : "Mark as bought");
    bought.onclick = () => ctx.emit({ type: ctx.ev("bought"), id: c.id, bought: !c.bought });
    const cancel = document.createElement("button"); cancel.type = "button"; cancel.className = "giftlist-x";
    cancel.textContent = "×"; cancel.setAttribute("aria-label", "Cancel your reservation");
    cancel.onclick = () => ctx.emit({ type: ctx.ev("unclaim"), id: c.id });
    wrap.append(bought, cancel);
  }
  return wrap;
}

function addWish(args, ctx) {
  const text = (args || "").trim();
  if (!text) return ctx.reply({ text: "Usage: /wish <thing> — e.g. /wish a cosy scarf" });
  ctx.emit({ type: ctx.ev("wish"), id: ctx.id(), text });
  ctx.reply({ text: `Added “${text}” to your wishlist.`, short: `wished for ${text}` });
}
