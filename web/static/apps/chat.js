// Chat, as a mini-app — the existing chat retooled onto the framework, not a
// parallel one. It speaks the wire protocol we already have: the composer
// emits a classic untyped payload (identical to the classic composer's, so
// every client renders it), and the host (chat.js) feeds the app everything
// the classic feed consumes:
//
//   chat.msg     ← each stored message's decrypted payload (text, attachment
//                  metadata, replyTo), history / live / scroll-back alike
//   chat.react   ← the server's reaction frames / load-time reaction lists
//   chat.edit    ← edit frames (server-verified author), decrypted
//   chat.delete  ← delete frames (server-verified author, hard-deleted)
//
// Those four are hostEvents — host-only fold handlers, never wire types — so a
// member cannot spoof a reaction/edit/delete by posting a typed message; the
// server-enforced mechanisms stay the only path in. Actions out (send, react,
// edit, unsend, upload, unfurl, older pages) go back through the same classic
// machinery via the narrow host bridge below. Typing is the one wire type the
// app owns, as a relay-only ephemeral event.
//
// Enabled per-device via localStorage "lchat-chat-lab" = "1" (see chat.js):
// lab group/DM threads render this app full-pane instead of the classic feed.
import { defineApp, keyedList, runCommand, messageActionsFor } from "../apps.js";
import { blockTokens, richTokens, replySnippet, formatBytes, emojiOnlyCount, firstLink, youtubeId } from "../format.js";
import { emojify } from "../emoji.js";
import { fileIcon, shouldSend } from "../ui.js";

// The host bridge: chat.js injects the pieces that are server mechanisms or
// key-holding machinery, not events — the app never touches crypto or tokens.
//   react(threadId, sid, emoji, on)      classic react/unreact WS frames
//   del(threadId, sid)                   classic delete frame (server-verified)
//   edit(threadId, sid, payload)         re-encrypt + classic edit frame
//   loadBlob(threadId, att) → url        fetch + decrypt an attachment blob
//   upload(threadId, file) → att | null  downscale/allow-list/encrypt/upload
//   unfurl(url) → preview | null         the OpenGraph card data
//   loadOlder(threadId, beforeSid) → n   fold an older history page
let host = null;
export function setHost(h) {
  host = h;
}

const REACTIONS = ["👍", "❤️", "😂", "😮", "😢", "🎉"]; // mirrors allowedReactions (hub.go)
const EDIT_WINDOW_MS = 15 * 60 * 1000; // mirrors editWindow (hub.go); server enforces it
const MARK_TAG = { b: "strong", i: "em", s: "s", code: "code" };
const coarse = typeof matchMedia !== "undefined" && matchMedia("(pointer: coarse)").matches;

// Per-thread presence: name → epoch ms until which they count as typing.
// Ephemeral events never fold, so this lives outside reducer state — it's
// transient UI, allowed to differ between devices.
const typing = new Map(); // threadId → Map(name → until)
const refreshTyping = new Map(); // threadId → fn redrawing the typing line

function typingNames(threadId, exceptName) {
  const m = typing.get(threadId);
  if (!m) return [];
  const now = Date.now();
  const out = [];
  for (const [name, until] of m) {
    if (until <= now) m.delete(name);
    else if (name && name !== exceptName) out.push(name);
  }
  return out;
}

// My reaction toggles this session, keyed "sid emoji" — live reaction frames
// carry counts without a per-user "mine", so the render merges this in.
const myReactions = new Map();

// The composer controller for each mounted thread, so bubble actions (Reply,
// Edit) can reach the composer they share a pane with. Rebuilt with the
// skeleton on each open; stale entries are simply replaced.
const composers = new Map(); // threadId → { startReply(item), startEdit(item) }

// Unfurl results cached by URL so a bubble re-render (rev bump from a
// reaction) doesn't refetch the preview.
const unfurls = new Map(); // url → Promise<preview | null>

function clockTime(ts) {
  try {
    return new Date(ts).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  } catch {
    return "";
  }
}
function dayLabel(ts) {
  try {
    return new Date(ts).toLocaleDateString([], { weekday: "short", month: "short", day: "numeric" });
  } catch {
    return "";
  }
}

// viewItems derives the render list from folded messages: a day-separator
// label when the calendar day changes, whether to show the sender's name
// (start of a sender run — name changes or >5 min since their previous), and
// each message's reply tally (how many later messages quote it). Pure and
// exported for tests; the composite rev makes keyedList re-render a bubble
// when its OWN content changes or its neighbours change its grouping/tally.
export function viewItems(msgs) {
  const replyCounts = new Map(); // parent sid → replies
  for (const m of msgs) {
    if (m.reply && m.reply.id) replyCounts.set(m.reply.id, (replyCounts.get(m.reply.id) || 0) + 1);
  }
  const out = [];
  let prev = null;
  for (const m of msgs) {
    const daySep = !prev || dayLabel(prev.ts) !== dayLabel(m.ts) ? dayLabel(m.ts) : null;
    const showName = !!daySep || !prev || prev.name !== m.name || m.ts - prev.ts > 5 * 60 * 1000;
    const replyCount = replyCounts.get(m.sid) || 0;
    out.push({ ...m, daySep, showName, replyCount, vrev: `${m.rev}|${daySep || ""}|${showName ? 1 : 0}|${replyCount}` });
    prev = m;
  }
  return out;
}

export const app = defineApp({
  name: "chat",
  title: "Chat",
  glyph: "💬",
  scope: "system", // mounted by the host in lab threads — never in the Apps menu
  snapshot: false, // state IS the message log; snapshotting would duplicate it
  incremental: true, // reconcile the pane in place — appends, not rebuilds

  initialState: () => ({ msgs: [] }),

  // The one wire type the app owns: typing, relay-only (handled by the
  // ephemeral hook below). The no-op fold claims the type; if a hostile client
  // stores one as a real message, it folds to nothing.
  events: {
    "chat.typing": (s) => s,
  },

  // Host-only folds: the existing protocol, translated. Messages key on the
  // server message id (the classic identity) and stay sorted by it, so a
  // scroll-back page folded later still lands before newer messages. `raw`
  // keeps the original payload fields (attachments with w/h, replyTo, name…)
  // so an edit can rebuild the full payload exactly like the classic composer
  // ({ ...orig, text }). `rev` bumps on every in-place mutation so keyedList
  // re-renders exactly that bubble.
  hostEvents: {
    "chat.msg": (s, e, meta) => {
      const text = typeof e.text === "string" ? e.text : "";
      const atts = Array.isArray(e.attachments) ? e.attachments.filter((a) => a && a.id) : [];
      const sid = (meta && meta.id) || 0;
      if ((!text.trim() && !atts.length) || !sid) return s;
      if (s.msgs.some((m) => m.sid === sid)) return s; // re-fold — already present
      const raw = { name: e.name || "", text, ts: e.ts || ((meta && meta.ts) || 0) };
      if (e.uid) raw.uid = e.uid;
      if (atts.length) raw.attachments = atts.map((a) => ({ ...a }));
      if (e.replyTo) raw.replyTo = { ...e.replyTo };
      const msgs = [
        ...s.msgs,
        {
          id: "m" + sid,
          sid,
          text,
          name: raw.name,
          uid: e.uid || "",
          ts: raw.ts,
          attachments: raw.attachments || [],
          reply: e.replyTo ? { id: e.replyTo.id || 0, name: e.replyTo.name || "", snippet: e.replyTo.snippet || "" } : null,
          reactions: [],
          edited: false,
          raw,
          rev: 0,
        },
      ];
      msgs.sort((a, b) => a.sid - b.sid);
      return { msgs };
    },
    "chat.react": (s, e) => ({
      msgs: s.msgs.map((m) => (m.sid === e.msgId ? { ...m, reactions: e.reactions || [], rev: m.rev + 1 } : m)),
    }),
    "chat.edit": (s, e) => ({
      msgs: s.msgs.map((m) => {
        if (m.sid !== e.msgId) return m;
        const text = typeof e.text === "string" ? e.text : m.text;
        return { ...m, text, raw: { ...m.raw, text }, edited: true, rev: m.rev + 1 };
      }),
    }),
    "chat.delete": (s, e) => ({ msgs: s.msgs.filter((m) => m.sid !== e.msgId) }),
  },

  // Typing: relay-only, never stored or folded. The sender's own echo is
  // filtered by name at display time (typingNames' exceptName).
  ephemeral(e, ctx) {
    if (e.type !== "chat.typing" || !e.name) return;
    let m = typing.get(ctx.threadId);
    if (!m) typing.set(ctx.threadId, (m = new Map()));
    const secs = Math.min(Math.max(Number(e.expiry) || 0, 0), 60);
    if (secs === 0) m.delete(e.name);
    else m.set(e.name, Date.now() + secs * 1000);
    const refresh = refreshTyping.get(ctx.threadId);
    if (refresh) refresh();
  },

  styles: `
.chatapp-root { display: flex; flex-direction: column; flex: 1 1 auto; min-height: 0; width: 100%; }
.chatapp-feed { flex: 1 1 auto; min-height: 0; overflow-y: auto; display: flex; flex-direction: column; gap: 2px; padding: 4px 2px; }
.chatapp-item { display: flex; flex-direction: column; }
.chatapp-day { align-self: center; font-size: 11.5px; font-weight: 600; color: var(--muted); padding: 12px 0 4px; }
.chatapp-msg { display: flex; flex-direction: column; max-width: 78%; align-self: flex-start; position: relative; }
.chatapp-msg.mine { align-self: flex-end; align-items: flex-end; }
.chatapp-name { font-size: 11.5px; font-weight: 600; color: var(--muted); margin: 6px 10px 1px; }
.chatapp-reply {
  font-size: 12px; color: var(--muted); margin: 4px 10px 0;
  border-left: 2px solid var(--accent); padding-left: 6px;
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap; max-width: 260px;
}
.chatapp-bubble {
  background: var(--bubble-them); color: var(--ink);
  border-radius: 14px; padding: 7px 11px; font-size: 15px; line-height: 1.4;
  overflow-wrap: anywhere; white-space: pre-wrap;
}
.chatapp-msg.mine .chatapp-bubble { background: var(--accent); color: var(--accent-ink); }
.chatapp-bubble.jumbo { background: transparent; font-size: 44px; line-height: 1.2; padding: 2px 6px; }
.chatapp-bubble a { color: var(--link); overflow-wrap: anywhere; }
.chatapp-msg.mine .chatapp-bubble a { color: var(--accent-ink); text-decoration: underline; }
.chatapp-bubble pre {
  margin: 4px 0; padding: 8px 10px; border-radius: 8px; overflow-x: auto;
  background: var(--panel); color: var(--ink); font-size: 13px; white-space: pre;
}
.chatapp-bubble blockquote { margin: 4px 0; padding-left: 8px; border-left: 3px solid var(--border); color: var(--muted); }
.chatapp-bubble code { background: var(--panel); border-radius: 4px; padding: 0 4px; font-size: 0.9em; }
.chatapp-img { max-width: min(260px, 100%); border-radius: 12px; display: block; margin-top: 3px; cursor: var(--ui-cursor, pointer); }
.chatapp-att {
  display: flex; align-items: center; gap: 6px; font-size: 13px;
  background: var(--panel); color: var(--ink); border: 1px solid var(--border);
  border-radius: 10px; padding: 6px 10px; margin-top: 3px; max-width: 260px;
  text-decoration: none;
}
.chatapp-att-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.chatapp-att-size { flex: 0 0 auto; color: var(--muted); font-size: 11.5px; }
.chatapp-card {
  display: block; margin-top: 4px; max-width: 300px; border: 1px solid var(--border);
  border-radius: 12px; overflow: hidden; background: var(--panel); text-decoration: none;
}
.chatapp-card img { width: 100%; max-height: 150px; object-fit: cover; display: block; }
.chatapp-card-body { padding: 7px 10px; }
.chatapp-card-title { font-size: 13px; font-weight: 600; color: var(--ink); }
.chatapp-card-desc {
  font-size: 12px; color: var(--muted); margin-top: 2px;
  display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden;
}
.chatapp-card-host { font-size: 11px; color: var(--muted); margin-top: 3px; }
.chatapp-yt { position: relative; display: block; margin-top: 4px; max-width: 300px; border-radius: 12px; overflow: hidden; border: none; padding: 0; background: #000; cursor: var(--ui-cursor, pointer); }
.chatapp-yt img { width: 100%; display: block; opacity: 0.85; }
.chatapp-yt-play {
  position: absolute; inset: 0; display: flex; align-items: center; justify-content: center;
  font-size: 40px; color: #fff; text-shadow: 0 1px 6px rgba(0,0,0,0.6);
}
.chatapp-yt-frame { width: 100%; max-width: 300px; aspect-ratio: 16 / 9; border: none; border-radius: 12px; margin-top: 4px; }
.chatapp-meta { display: flex; align-items: center; gap: 6px; margin: 1px 10px 0; }
.chatapp-time { font-size: 10.5px; color: var(--muted); }
.chatapp-edited { font-size: 10.5px; color: var(--muted); font-style: italic; }
.chatapp-tally { font-size: 10.5px; color: var(--muted); }
.chatapp-mention { font-weight: 600; color: var(--accent); }
.chatapp-msg.mine .chatapp-mention { color: var(--accent-ink); text-decoration: underline; }
.chatapp-mention[role="button"] { cursor: var(--ui-cursor, pointer); }
.chatapp-acts { display: none; gap: 2px; margin: 2px 6px 0; }
.chatapp-msg:hover .chatapp-acts, .chatapp-msg.acts-open .chatapp-acts { display: flex; }
.chatapp-act {
  border: 1px solid var(--border); background: var(--panel); color: var(--muted);
  font-size: 12px; line-height: 1; border-radius: 8px; padding: 4px 7px;
  cursor: var(--ui-cursor, pointer);
}
.chatapp-act:hover { color: var(--ink); }
.chatapp-picker {
  position: absolute; bottom: 100%; margin-bottom: 4px; display: flex; gap: 2px;
  background: var(--panel); border: 1px solid var(--border); border-radius: 12px;
  padding: 4px 6px; z-index: 5;
}
.chatapp-msg.mine .chatapp-picker { right: 0; }
.chatapp-picker button { border: none; background: transparent; font-size: 18px; padding: 2px 4px; cursor: var(--ui-cursor, pointer); }
.chatapp-reactions { display: flex; flex-wrap: wrap; gap: 4px; margin: 3px 8px 0; }
.chatapp-pill {
  display: inline-flex; align-items: center; gap: 3px; font-size: 12px;
  background: var(--panel); color: var(--ink); border: 1px solid var(--border);
  border-radius: 10px; padding: 1px 7px; cursor: var(--ui-cursor, pointer);
}
.chatapp-pill.mine { border-color: var(--accent); }
.chatapp-typing { flex: 0 0 auto; min-height: 18px; font-size: 12px; color: var(--muted); padding: 2px 10px; }
.chatapp-banner {
  flex: 0 0 auto; display: none; align-items: center; gap: 8px; font-size: 12.5px;
  color: var(--muted); background: var(--panel); border: 1px solid var(--border);
  border-radius: 10px; padding: 5px 10px; margin: 0 2px 6px;
}
.chatapp-banner.show { display: flex; }
.chatapp-banner-text { flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.chatapp-banner-x { flex: 0 0 auto; border: none; background: transparent; color: var(--muted); font-size: 15px; cursor: var(--ui-cursor, pointer); padding: 0 2px; }
.chatapp-staged { flex: 0 0 auto; display: none; gap: 6px; flex-wrap: wrap; margin: 0 2px 6px; }
.chatapp-staged.show { display: flex; }
.chatapp-chip {
  display: inline-flex; align-items: center; gap: 5px; font-size: 12px;
  background: var(--panel); border: 1px solid var(--border); border-radius: 10px; padding: 4px 8px;
}
.chatapp-chip button { border: none; background: transparent; color: var(--muted); cursor: var(--ui-cursor, pointer); padding: 0; font-size: 13px; }
.chatapp-compose { flex: 0 0 auto; display: flex; gap: 8px; padding: 8px 2px 2px; }
.chatapp-attach {
  flex: 0 0 auto; border: 1px solid var(--border); background: var(--panel); color: var(--muted);
  font-size: 16px; border-radius: 18px; padding: 0 12px; cursor: var(--ui-cursor, pointer);
}
.chatapp-input {
  flex: 1 1 auto; min-width: 0; padding: 9px 12px; font: inherit; font-size: 15px;
  color: var(--ink); background: var(--panel);
  border: 1px solid var(--border); border-radius: 18px;
  resize: none; line-height: 1.4; max-height: 120px;
}
.chatapp-input::placeholder { color: var(--muted); }
.chatapp-input:focus { outline: none; border-color: var(--accent); }
.chatapp-send {
  flex: 0 0 auto; padding: 9px 16px; font: inherit; font-size: 14px; font-weight: 600;
  color: var(--accent-ink); background: var(--accent);
  border: none; border-radius: 18px; cursor: var(--ui-cursor, pointer);
}
.chatapp-send:disabled { opacity: 0.5; cursor: default; }
.chatapp-lightbox {
  position: fixed; inset: 0; background: rgba(0,0,0,0.85); z-index: 60;
  display: flex; align-items: center; justify-content: center; cursor: var(--ui-cursor, pointer);
}
.chatapp-lightbox img { max-width: 94vw; max-height: 94vh; border-radius: 6px; }
.chatapp-lab { flex: 0 0 auto; text-align: center; font-size: 11px; color: var(--muted); padding: 2px 0 6px; }
`,

  // Incremental render: the skeleton (feed / typing / banners / composer) is
  // built once and kept; each state change only reconciles the bubble list via
  // keyedList (composite vrev re-renders a bubble when its content OR its
  // grouping changes). Scroll stays pinned to the bottom unless scrolled up.
  render(state, el, ctx) {
    let root = el.querySelector(":scope > .chatapp-root");
    if (!root) {
      root = buildSkeleton(el, ctx);
    }
    const feed = root.querySelector(".chatapp-feed");
    const wasAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 60 || !feed.childElementCount;

    const msgs = (state && state.msgs) || [];
    keyedList(feed, viewItems(msgs), {
      key: (m) => m.id,
      rev: (m) => m.vrev,
      render: (m) => renderItem(m, ctx),
    });
    if (wasAtBottom) feed.scrollTop = feed.scrollHeight;

    // Presence line + pruning ticker (framework-managed).
    const typingEl = root.querySelector(".chatapp-typing");
    const myName = () => {
      const mine = msgs.find((m) => m.uid && m.uid === ctx.me);
      return mine ? mine.name : null;
    };
    const drawTyping = () => {
      const names = typingNames(ctx.threadId, myName());
      typingEl.textContent = names.length
        ? names.length === 1
          ? `${names[0]} is typing…`
          : `${names.slice(0, 2).join(", ")}${names.length > 2 ? " and others" : ""} are typing…`
        : "";
    };
    refreshTyping.set(ctx.threadId, drawTyping);
    drawTyping();
    ctx.interval(drawTyping, 2000);
    ctx.onCleanup(() => {
      if (refreshTyping.get(ctx.threadId) === drawTyping) refreshTyping.delete(ctx.threadId);
    });
  },
});

// ---- bubbles --------------------------------------------------------------

// renderItem builds one feed row: an optional day separator, then the message —
// name (start of a sender run), reply quote, rich-text bubble, images / file
// chips, a YouTube or link-preview card, reaction pills, time + edited marker,
// and the action strip (react / reply / copy / edit / delete). All user
// content lands via textContent, never innerHTML.
function renderItem(m, ctx) {
  const item = document.createElement("div");
  item.className = "chatapp-item";

  if (m.daySep) {
    const day = document.createElement("div");
    day.className = "chatapp-day";
    day.textContent = m.daySep;
    item.appendChild(day);
  }

  const mine = !!m.uid && m.uid === ctx.me;
  const wrap = document.createElement("div");
  wrap.className = "chatapp-msg" + (mine ? " mine" : "");

  if (!mine && m.name && m.showName) {
    const name = document.createElement("div");
    name.className = "chatapp-name";
    name.textContent = m.name;
    wrap.appendChild(name);
  }

  if (m.reply && (m.reply.name || m.reply.snippet)) {
    const reply = document.createElement("div");
    reply.className = "chatapp-reply";
    reply.textContent = m.reply.name ? `${m.reply.name}: ${m.reply.snippet}` : m.reply.snippet;
    wrap.appendChild(reply);
  }

  if (m.text.trim()) {
    const bubble = document.createElement("div");
    const jumbo = !m.attachments.length && emojiOnlyCount(m.text) > 0;
    bubble.className = "chatapp-bubble" + (jumbo ? " jumbo" : "");
    renderRichText(bubble, m.text);
    wrap.appendChild(bubble);
  }

  for (const a of m.attachments) {
    wrap.appendChild(a.type && a.type.startsWith("image/") ? renderImage(a, ctx) : renderFileChip(a, ctx));
  }

  // One link extra per message: a click-to-play YouTube card (built purely
  // from the URL — the server never sees it), else the OpenGraph unfurl card.
  const link = firstLink(m.text);
  if (link && !m.attachments.length) {
    const yt = youtubeId(link);
    if (yt) wrap.appendChild(renderYouTube(yt));
    else addUnfurlCard(wrap, link);
  }

  if (m.reactions && m.reactions.length) {
    const row = document.createElement("div");
    row.className = "chatapp-reactions";
    for (const r of m.reactions) {
      const localKey = m.sid + " " + r.emoji;
      const isMine = myReactions.has(localKey) ? myReactions.get(localKey) : !!r.mine;
      const pill = document.createElement("button");
      pill.type = "button";
      pill.className = "chatapp-pill" + (isMine ? " mine" : "");
      pill.textContent = `${r.emoji} ${r.count}`;
      pill.onclick = () => {
        if (!host) return;
        myReactions.set(localKey, !isMine);
        host.react(ctx.threadId, m.sid, r.emoji, !isMine);
      };
      row.appendChild(pill);
    }
    wrap.appendChild(row);
  }

  const meta = document.createElement("div");
  meta.className = "chatapp-meta";
  if (m.ts) {
    const time = document.createElement("span");
    time.className = "chatapp-time";
    time.textContent = clockTime(m.ts);
    meta.appendChild(time);
  }
  if (m.edited) {
    const ed = document.createElement("span");
    ed.className = "chatapp-edited";
    ed.textContent = "edited";
    meta.appendChild(ed);
  }
  if (m.replyCount) {
    const rc = document.createElement("span");
    rc.className = "chatapp-tally";
    rc.textContent = `↩ ${m.replyCount} ${m.replyCount === 1 ? "reply" : "replies"}`;
    meta.appendChild(rc);
  }
  wrap.appendChild(meta);

  wrap.appendChild(buildActions(m, mine, wrap, ctx));

  if (coarse) {
    // Touch has no hover: a tap toggles the action strip, a long-press opens
    // it directly (the classic long-press menu's equivalent), and swiping the
    // message right starts a quick reply — same gesture as the classic feed.
    let pressTimer = 0;
    let startX = 0;
    let startY = 0;
    let swiping = false;
    wrap.addEventListener("click", (e) => {
      if (e.target.closest("a, button, img, iframe")) return;
      wrap.classList.toggle("acts-open");
    });
    wrap.addEventListener("pointerdown", (e) => {
      startX = e.clientX;
      startY = e.clientY;
      swiping = false;
      clearTimeout(pressTimer);
      pressTimer = setTimeout(() => wrap.classList.add("acts-open"), 450);
    });
    wrap.addEventListener("pointermove", (e) => {
      const dx = e.clientX - startX;
      const dy = e.clientY - startY;
      if (Math.abs(dx) > 10 || Math.abs(dy) > 10) clearTimeout(pressTimer);
      if (dx > 12 && Math.abs(dy) < 30) {
        swiping = true;
        wrap.style.transform = `translateX(${Math.min(dx, 64)}px)`;
      }
    });
    const endSwipe = (e) => {
      clearTimeout(pressTimer);
      if (!swiping) return;
      const dx = e.clientX - startX;
      wrap.style.transform = "";
      swiping = false;
      if (dx > 48) {
        const ctl = composers.get(ctx.threadId);
        if (ctl) ctl.startReply(m);
      }
    };
    wrap.addEventListener("pointerup", endSwipe);
    wrap.addEventListener("pointercancel", endSwipe);
  }

  item.appendChild(wrap);
  return item;
}

// Rich text exactly like the classic feed: block structure first (``` fences,
// > quotes), then inline links/marks, then @mentions inside the plain runs.
// Built from the same pure tokenizers, so the two feeds can't drift;
// textContent everywhere.
function escapeRegExp(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}
function renderRichText(el, text) {
  // Mention pattern from the roster's (decrypted) labels, via the host —
  // longest-first so "@Al B" wins over "@Al". Rebuilt per message; cheap.
  const labels = host && host.mentionNames ? host.mentionNames() : [];
  const mentionRe = labels.length
    ? new RegExp("@(?:" + labels.sort((a, b) => b.length - a.length).map(escapeRegExp).join("|") + ")(?![\\w])", "g")
    : null;
  const plain = (target, t) => {
    if (!mentionRe) {
      target.appendChild(document.createTextNode(t));
      return;
    }
    mentionRe.lastIndex = 0;
    let last = 0;
    let m;
    while ((m = mentionRe.exec(t))) {
      const prevCh = t[m.index - 1];
      if (prevCh !== undefined && /[\w@.]/.test(prevCh)) continue; // mid-word / email → not a mention
      if (m.index > last) target.appendChild(document.createTextNode(t.slice(last, m.index)));
      const span = document.createElement("span");
      span.className = "chatapp-mention";
      span.textContent = m[0];
      const label = m[0].slice(1);
      if (host && host.mention) {
        span.setAttribute("role", "button");
        span.tabIndex = 0;
        span.onclick = (e) => {
          e.stopPropagation();
          host.mention(label, span);
        };
      }
      target.appendChild(span);
      last = m.index + m[0].length;
    }
    if (last < t.length) target.appendChild(document.createTextNode(t.slice(last)));
  };
  const inline = (target, t) => {
    for (const tok of richTokens(t)) {
      if (tok.href) {
        const a = document.createElement("a");
        a.href = tok.href;
        a.target = "_blank";
        a.rel = "noopener noreferrer";
        a.textContent = tok.text;
        target.appendChild(a);
      } else if (tok.mark) {
        const w = document.createElement(MARK_TAG[tok.mark]);
        w.textContent = tok.text;
        target.appendChild(w);
      } else {
        plain(target, tok.text);
      }
    }
  };
  for (const b of blockTokens(text)) {
    if (b.type === "code") {
      const pre = document.createElement("pre");
      const code = document.createElement("code");
      code.textContent = b.text;
      pre.appendChild(code);
      el.appendChild(pre);
    } else if (b.type === "quote") {
      const q = document.createElement("blockquote");
      inline(q, b.text);
      el.appendChild(q);
    } else {
      inline(el, b.text);
    }
  }
}

function renderImage(a, ctx) {
  const img = document.createElement("img");
  img.className = "chatapp-img";
  img.alt = a.name || "photo";
  if (a.w && a.h) {
    img.width = a.w;
    img.height = a.h;
  }
  if (host) {
    host.loadBlob(ctx.threadId, a).then((url) => {
      if (url) img.src = url;
    });
  }
  img.onclick = () => {
    if (!img.src) return;
    const back = document.createElement("div");
    back.className = "chatapp-lightbox";
    const big = document.createElement("img");
    big.src = img.src;
    big.alt = img.alt;
    back.appendChild(big);
    back.onclick = () => back.remove();
    document.body.appendChild(back);
  };
  return img;
}

function renderFileChip(a, ctx) {
  const card = document.createElement("a");
  card.className = "chatapp-att";
  card.href = "#";
  card.download = a.name || "file";
  const icon = document.createElement("span");
  icon.textContent = fileIcon(a.name);
  const nm = document.createElement("span");
  nm.className = "chatapp-att-name";
  nm.textContent = a.name || "file";
  card.append(icon, nm);
  if (a.size) {
    const sz = document.createElement("span");
    sz.className = "chatapp-att-size";
    sz.textContent = formatBytes(a.size);
    card.appendChild(sz);
  }
  card.addEventListener("click", (e) => {
    if (card.getAttribute("href") === "#") e.preventDefault();
  });
  if (host) {
    host.loadBlob(ctx.threadId, a).then((url) => {
      if (url) card.href = url;
    });
  }
  return card;
}

// A click-to-play YouTube card: thumbnail from the video id, swapped for the
// privacy-friendly nocookie embed on tap — same approach as the classic feed.
function renderYouTube(yt) {
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "chatapp-yt";
  const img = document.createElement("img");
  img.alt = "YouTube video";
  img.src = `https://i.ytimg.com/vi/${yt.id}/hqdefault.jpg`;
  const play = document.createElement("span");
  play.className = "chatapp-yt-play";
  play.textContent = "▶";
  btn.append(img, play);
  btn.onclick = () => {
    const frame = document.createElement("iframe");
    frame.className = "chatapp-yt-frame";
    frame.src = `https://www.youtube-nocookie.com/embed/${yt.id}?autoplay=1&rel=0` + (yt.start ? `&start=${yt.start}` : "");
    frame.allow = "autoplay; encrypted-media; fullscreen; picture-in-picture";
    frame.allowFullscreen = true;
    frame.title = "YouTube video";
    btn.replaceWith(frame);
  };
  return btn;
}

// The OpenGraph card, fetched through the host (the documented unfurl
// exception: the server briefly sees the URL). Cached per URL so a bubble
// re-render never refetches.
function addUnfurlCard(wrap, url) {
  if (!host || !host.unfurl) return;
  if (!unfurls.has(url)) unfurls.set(url, host.unfurl(url).catch(() => null));
  unfurls.get(url).then((pv) => {
    if (!pv || !pv.ok || (!pv.title && !pv.image) || !wrap.isConnected) return;
    const card = document.createElement("a");
    card.className = "chatapp-card";
    card.href = url;
    card.target = "_blank";
    card.rel = "noopener noreferrer";
    if (pv.image) {
      const img = document.createElement("img");
      img.alt = "";
      img.src = pv.image;
      img.onerror = () => img.remove();
      card.appendChild(img);
    }
    const body = document.createElement("div");
    body.className = "chatapp-card-body";
    if (pv.title) {
      const t = document.createElement("div");
      t.className = "chatapp-card-title";
      t.textContent = pv.title;
      body.appendChild(t);
    }
    if (pv.description) {
      const d = document.createElement("div");
      d.className = "chatapp-card-desc";
      d.textContent = pv.description;
      body.appendChild(d);
    }
    try {
      const h = document.createElement("div");
      h.className = "chatapp-card-host";
      h.textContent = new URL(url).hostname;
      body.appendChild(h);
    } catch {}
    card.appendChild(body);
    wrap.appendChild(card);
  });
}

// The action strip: React opens the six-emoji picker (the same fixed set the
// server accepts), Reply/Edit hand off to the composer, Copy uses the
// clipboard, Delete is the classic confirm + server-verified hard delete.
function buildActions(m, mine, wrap, ctx) {
  const acts = document.createElement("div");
  acts.className = "chatapp-acts";
  const btn = (label, title, fn) => {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "chatapp-act";
    b.textContent = label;
    b.title = title;
    b.onclick = fn;
    acts.appendChild(b);
    return b;
  };

  btn("😀", "React", () => {
    const open = wrap.querySelector(".chatapp-picker");
    if (open) {
      open.remove();
      return;
    }
    const picker = document.createElement("div");
    picker.className = "chatapp-picker";
    for (const emoji of REACTIONS) {
      const e = document.createElement("button");
      e.type = "button";
      e.textContent = emoji;
      e.onclick = () => {
        picker.remove();
        if (!host) return;
        const localKey = m.sid + " " + emoji;
        const cur = m.reactions.find((r) => r.emoji === emoji);
        const isMine = myReactions.has(localKey) ? myReactions.get(localKey) : !!(cur && cur.mine);
        myReactions.set(localKey, !isMine);
        host.react(ctx.threadId, m.sid, emoji, !isMine);
      };
      picker.appendChild(e);
    }
    wrap.appendChild(picker);
  });

  btn("↩", "Reply", () => {
    const ctl = composers.get(ctx.threadId);
    if (ctl) ctl.startReply(m);
  });

  if (m.text.trim()) {
    btn("⧉", "Copy", () => {
      try {
        navigator.clipboard.writeText(m.text);
      } catch {}
    });
  }

  if (mine && m.text.trim() && Date.now() - m.ts < EDIT_WINDOW_MS) {
    btn("✏️", "Edit", () => {
      const ctl = composers.get(ctx.threadId);
      if (ctl) ctl.startEdit(m);
    });
  }

  // Other apps' contributions to this message (e.g. bookmarks' "Save link"),
  // exactly like the classic menus — chat is a framework citizen too.
  for (const a of messageActionsFor({ text: m.text, from: m.name })) {
    btn(a.glyph || "＋", a.label, () => a.run());
  }

  if (mine && host) {
    btn("🗑", "Delete", () => {
      if (confirm("Delete this message for everyone? This can't be undone.")) host.del(ctx.threadId, m.sid);
    });
  }

  return acts;
}

// ---- skeleton: feed, typing, banners, staging, composer --------------------

// buildSkeleton constructs the once-per-mount frame and the composer
// controller. Send emits the classic untyped payload — text (emojified, like
// the classic composer), staged attachments' metadata, and the reply link —
// so every client, lab or classic, reads it identically. Editing re-sends the
// full original payload with new text through the host bridge, exactly like
// the classic edit path ({ ...orig, text }).
function buildSkeleton(el, ctx) {
  const root = document.createElement("div");
  root.className = "chatapp-root";

  const feed = document.createElement("div");
  feed.className = "chatapp-feed";

  const typingLine = document.createElement("div");
  typingLine.className = "chatapp-typing";

  const banner = document.createElement("div");
  banner.className = "chatapp-banner";
  const bannerText = document.createElement("span");
  bannerText.className = "chatapp-banner-text";
  const bannerX = document.createElement("button");
  bannerX.type = "button";
  bannerX.className = "chatapp-banner-x";
  bannerX.setAttribute("aria-label", "Cancel");
  bannerX.textContent = "×";
  banner.append(bannerText, bannerX);

  const staged = document.createElement("div");
  staged.className = "chatapp-staged";

  const compose = document.createElement("form");
  compose.className = "chatapp-compose";
  const attach = document.createElement("button");
  attach.type = "button";
  attach.className = "chatapp-attach";
  attach.setAttribute("aria-label", "Add attachment");
  attach.textContent = "＋";
  const fileInput = document.createElement("input");
  fileInput.type = "file";
  fileInput.multiple = true;
  fileInput.hidden = true;
  // A textarea (not an input) so multi-line messages compose like the classic
  // feed: desktop Enter sends / Shift+Enter newlines, touch Enter newlines and
  // the send button sends (shouldSend — the same platform rule).
  const input = document.createElement("textarea");
  input.className = "chatapp-input";
  input.rows = 1;
  input.placeholder = "Message";
  input.setAttribute("aria-label", "Message");
  const send = document.createElement("button");
  send.type = "submit";
  send.className = "chatapp-send";
  send.textContent = "Send";
  compose.append(attach, fileInput, input, send);

  const badge = document.createElement("div");
  badge.className = "chatapp-lab";
  badge.textContent = "chat-as-an-app lab · classic feed still available";

  root.append(feed, typingLine, banner, staged, compose, badge);
  el.appendChild(root);

  // ---- composer state (per mount; a fresh open rebuilds it clean) ----
  let replyTo = null; // { id, name, snippet } — the classic payload shape
  let editing = null; // the item being edited
  let pending = []; // staged attachments: { att | null (uploading), name, uid }
  let stageSeq = 0;

  const refreshBanner = () => {
    if (editing) {
      bannerText.textContent = `Editing: ${editing.text}`;
      banner.classList.add("show");
    } else if (replyTo) {
      bannerText.textContent = `Replying to ${replyTo.name}: ${replyTo.snippet}`;
      banner.classList.add("show");
    } else {
      banner.classList.remove("show");
    }
  };
  const refreshStaged = () => {
    staged.textContent = "";
    staged.classList.toggle("show", pending.length > 0);
    for (const p of pending) {
      const chip = document.createElement("span");
      chip.className = "chatapp-chip";
      const label = document.createElement("span");
      label.textContent = p.att ? `${fileIcon(p.name)} ${p.name}` : `⏳ ${p.name}`;
      const x = document.createElement("button");
      x.type = "button";
      x.setAttribute("aria-label", "Remove attachment");
      x.textContent = "×";
      x.onclick = () => {
        pending = pending.filter((q) => q !== p);
        refreshStaged();
        refreshSend();
      };
      chip.append(label, x);
      staged.appendChild(chip);
    }
  };
  // Send stays disabled while an upload is in flight, so a still-uploading
  // file can't be silently dropped from the message (mirrors the classic rule).
  const refreshSend = () => {
    send.disabled = pending.some((p) => !p.att);
  };

  const cancelCompose = () => {
    replyTo = null;
    editing = null;
    refreshBanner();
  };
  bannerX.onclick = () => {
    cancelCompose();
    input.focus();
  };

  composers.set(ctx.threadId, {
    startReply(m) {
      editing = null;
      replyTo = { id: m.sid, name: m.name, snippet: replySnippet(m.raw) };
      refreshBanner();
      input.focus();
    },
    startEdit(m) {
      replyTo = null;
      editing = m;
      input.value = m.text;
      refreshBanner();
      input.focus();
    },
  });

  // stageFiles is the one staging path — the attach button, a paste, and a
  // drag-drop all land here, uploading through the host (same downscale /
  // allow-list / encrypt pipeline as the classic composer).
  const stageFiles = async (files) => {
    if (!host || !host.upload) return;
    for (const file of files) {
      const entry = { att: null, name: file.name || "file", uid: ++stageSeq };
      pending.push(entry);
      refreshStaged();
      refreshSend();
      const att = await host.upload(ctx.threadId, file);
      if (!pending.includes(entry)) continue; // removed while uploading
      if (att) {
        entry.att = att;
        entry.name = att.name || entry.name;
      } else {
        pending = pending.filter((q) => q !== entry);
        alert("Couldn't add that file.");
      }
      refreshStaged();
      refreshSend();
    }
  };
  attach.onclick = () => fileInput.click();
  fileInput.onchange = () => {
    const files = [...(fileInput.files || [])];
    fileInput.value = "";
    stageFiles(files);
  };
  // Paste an image straight into the composer, like the classic feed.
  input.addEventListener("paste", (e) => {
    const files = [...((e.clipboardData && e.clipboardData.files) || [])];
    if (files.length) {
      e.preventDefault();
      stageFiles(files);
    }
  });
  // Drop files anywhere on the feed to stage them.
  feed.addEventListener("dragover", (e) => {
    if (e.dataTransfer && [...e.dataTransfer.types].includes("Files")) e.preventDefault();
  });
  feed.addEventListener("drop", (e) => {
    const files = [...((e.dataTransfer && e.dataTransfer.files) || [])];
    if (files.length) {
      e.preventDefault();
      stageFiles(files);
    }
  });

  // Throttled typing beats while composing (8s expiry, like the classic feed's
  // beats); receivers expire them on their own, so no explicit stop is needed.
  // The textarea also auto-grows to its content (capped), like the classic one.
  let lastBeat = 0;
  input.oninput = () => {
    input.style.height = "auto";
    input.style.height = Math.min(input.scrollHeight, 120) + "px";
    const now = Date.now();
    if (input.value && now - lastBeat > 4000) {
      lastBeat = now;
      ctx.emitEphemeral({ type: "chat.typing", expiry: 8 });
    }
  };
  input.onkeydown = (e) => {
    // Desktop Enter sends (Shift+Enter newlines); touch Enter newlines.
    if (shouldSend(e, coarse)) {
      e.preventDefault();
      compose.requestSubmit();
      return;
    }
    if (e.key === "Escape" && (editing || replyTo)) {
      const wasEditing = !!editing;
      cancelCompose();
      if (wasEditing) input.value = "";
    }
    // ↑ on an empty composer edits your latest still-editable message,
    // mirroring the classic feed.
    if (e.key === "ArrowUp" && !input.value && !editing) {
      const state = ctx.getState();
      const mine = ((state && state.msgs) || [])
        .filter((m) => m.uid && m.uid === ctx.me && m.text.trim() && Date.now() - m.ts < EDIT_WINDOW_MS)
        .pop();
      if (mine) {
        e.preventDefault();
        composers.get(ctx.threadId).startEdit(mine);
      }
    }
  };

  compose.onsubmit = (ev) => {
    ev.preventDefault();
    if (pending.some((p) => !p.att)) return; // still uploading
    const text = emojify(input.value.trim()); // :tada: → 🎉, like the classic composer
    const resetInput = () => {
      input.value = "";
      input.style.height = "auto";
    };
    // A slash command handled by a mini-app ("/todo buy milk") emits its event
    // instead of sending a chat message — same rule as the classic composer,
    // and skipped while editing so a message starting with "/" stays editable.
    if (!editing && runCommand(text, ctx.threadId)) {
      resetInput();
      return;
    }
    if (editing) {
      if (text && host && host.edit) host.edit(ctx.threadId, editing.sid, { ...editing.raw, text });
      resetInput();
      cancelCompose();
      return;
    }
    if (!text && !pending.length) return;
    const payload = { text };
    if (pending.length) payload.attachments = pending.map((p) => p.att);
    if (replyTo) payload.replyTo = replyTo;
    ctx.emit(payload); // classic wire shape — no type, one protocol
    resetInput();
    pending = [];
    cancelCompose();
    refreshStaged();
    refreshSend();
    input.focus();
  };

  // Scroll-back pagination: nearing the top folds the previous history page
  // (through the host, which owns tokens + decryption), then restores the
  // reader's place by anchoring the scroll offset across the prepend.
  let loadingOlder = false;
  let exhausted = false;
  feed.addEventListener("scroll", async () => {
    if (loadingOlder || exhausted || feed.scrollTop > 60) return;
    const state = ctx.getState();
    const oldest = state && state.msgs.length ? state.msgs[0].sid : 0;
    if (!oldest || !host || !host.loadOlder) return;
    loadingOlder = true;
    const prevHeight = feed.scrollHeight;
    const n = await host.loadOlder(ctx.threadId, oldest);
    if (n === 0) exhausted = true;
    feed.scrollTop += feed.scrollHeight - prevHeight;
    loadingOlder = false;
  });

  return root;
}
