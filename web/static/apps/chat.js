// Chat, as a mini-app — the lab proof that the core chatting experience can
// ride the same framework as todo/poll/remind. Crucially this is the EXISTING
// chat retooled, not a parallel one: it speaks the wire protocol we already
// have. The composer emits a classic untyped { text } payload (identical to
// the classic composer's, so every client renders it), and the host (chat.js)
// feeds the app everything the classic feed consumes:
//
//   chat.msg     ← each stored message's decrypted payload (text, attachments
//                  metadata, replyTo), history and live alike
//   chat.react   ← the server's reaction frames / load-time reaction lists
//   chat.edit    ← edit frames (server-verified author), decrypted
//   chat.delete  ← delete frames (server-verified author, hard-deleted)
//
// Those four are hostEvents — host-only fold handlers, never wire types — so a
// member cannot spoof a reaction/edit/delete by posting a typed message; the
// server-enforced mechanisms stay the only path in, exactly as in the classic
// feed. Actions out (react, unsend) go back through the same WS frames via the
// narrow host bridge below. Typing is the one wire type the app owns, as a
// relay-only ephemeral event.
//
// Enabled per-device via localStorage "lchat-chat-lab" = "1" (see chat.js):
// lab group/DM threads render this app full-pane instead of the classic feed.
//
// Still on the parity roadmap (render-only today, or classic-only): sending
// attachments, replying/editing from the lab composer, link previews, rich
// text, scroll-back pagination.
import { defineApp, addItem, keyedList } from "../apps.js";
import { formatBytes } from "../format.js";

// The host bridge: chat.js injects the actions that are server mechanisms, not
// events — react/unreact and delete ride the classic WS frames.
let host = null;
export function setHost(h) {
  host = h;
}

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

// A short clock time for a bubble ("14:32"), locale-aware.
function clockTime(ts) {
  try {
    return new Date(ts).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  } catch {
    return "";
  }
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
  // server message id (the classic identity), so re-folds dedupe and
  // reactions/edits/deletes can target them. `rev` bumps on every in-place
  // mutation so keyedList re-renders exactly that bubble.
  hostEvents: {
    "chat.msg": (s, e, meta) => {
      const text = typeof e.text === "string" ? e.text.trim() : "";
      const atts = Array.isArray(e.attachments)
        ? e.attachments.filter((a) => a && (a.name || a.type)).map((a) => ({ name: a.name || "", type: a.type || "", size: a.size || 0 }))
        : [];
      const sid = (meta && meta.id) || 0;
      if ((!text && !atts.length) || !sid) return s;
      return {
        msgs: addItem(s.msgs, {
          id: "m" + sid,
          sid,
          text,
          name: e.name || "",
          uid: e.uid || "",
          ts: e.ts || ((meta && meta.ts) || 0),
          attachments: atts,
          reply: e.replyTo ? { name: e.replyTo.name || "", snippet: e.replyTo.snippet || "" } : null,
          reactions: [],
          edited: false,
          rev: 0,
        }),
      };
    },
    "chat.react": (s, e) => ({
      msgs: s.msgs.map((m) => (m.sid === e.msgId ? { ...m, reactions: e.reactions || [], rev: m.rev + 1 } : m)),
    }),
    "chat.edit": (s, e) => ({
      msgs: s.msgs.map((m) =>
        m.sid === e.msgId ? { ...m, text: typeof e.text === "string" ? e.text : m.text, edited: true, rev: m.rev + 1 } : m,
      ),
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
.chatapp-att {
  display: flex; align-items: center; gap: 6px; font-size: 13px;
  background: var(--panel); color: var(--ink); border: 1px solid var(--border);
  border-radius: 10px; padding: 6px 10px; margin-top: 3px; max-width: 260px;
}
.chatapp-att-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.chatapp-att-size { flex: 0 0 auto; color: var(--muted); font-size: 11.5px; }
.chatapp-meta { display: flex; align-items: center; gap: 6px; margin: 1px 10px 0; }
.chatapp-time { font-size: 10.5px; color: var(--muted); }
.chatapp-edited { font-size: 10.5px; color: var(--muted); font-style: italic; }
.chatapp-del {
  border: none; background: transparent; color: var(--muted); font-size: 13px;
  line-height: 1; padding: 0 2px; cursor: var(--ui-cursor, pointer); opacity: 0;
}
.chatapp-msg.mine:hover .chatapp-del, .chatapp-del:focus-visible { opacity: 1; }
@media (pointer: coarse) { .chatapp-msg.mine .chatapp-del { opacity: 1; } }
.chatapp-reactions { display: flex; flex-wrap: wrap; gap: 4px; margin: 3px 8px 0; }
.chatapp-pill {
  display: inline-flex; align-items: center; gap: 3px; font-size: 12px;
  background: var(--panel); color: var(--ink); border: 1px solid var(--border);
  border-radius: 10px; padding: 1px 7px; cursor: var(--ui-cursor, pointer);
}
.chatapp-pill.mine { border-color: var(--accent); }
.chatapp-typing { flex: 0 0 auto; min-height: 18px; font-size: 12px; color: var(--muted); padding: 2px 10px; }
.chatapp-compose { flex: 0 0 auto; display: flex; gap: 8px; padding: 8px 2px 2px; }
.chatapp-input {
  flex: 1 1 auto; min-width: 0; padding: 9px 12px; font: inherit; font-size: 15px;
  color: var(--ink); background: var(--panel);
  border: 1px solid var(--border); border-radius: 18px;
}
.chatapp-input::placeholder { color: var(--muted); }
.chatapp-input:focus { outline: none; border-color: var(--accent); }
.chatapp-send {
  flex: 0 0 auto; padding: 9px 16px; font: inherit; font-size: 14px; font-weight: 600;
  color: var(--accent-ink); background: var(--accent);
  border: none; border-radius: 18px; cursor: var(--ui-cursor, pointer);
}
.chatapp-lab { flex: 0 0 auto; text-align: center; font-size: 11px; color: var(--muted); padding: 2px 0 6px; }
`,

  // Incremental render: the skeleton (feed / typing line / composer) is built
  // once and kept; each state change only reconciles the bubble list via
  // keyedList (rev bumps re-render exactly the mutated bubble). Scroll stays
  // pinned to the bottom unless the user scrolled up.
  render(state, el, ctx) {
    let root = el.querySelector(":scope > .chatapp-root");
    if (!root) {
      root = buildSkeleton(el, ctx);
    }
    const feed = root.querySelector(".chatapp-feed");
    const wasAtBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 60 || !feed.childElementCount;

    const msgs = (state && state.msgs) || [];
    keyedList(feed, msgs, {
      key: (m) => m.id,
      rev: (m) => m.rev,
      render: (m) => renderBubble(m, ctx),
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

// renderBubble builds one message: optional sender name and reply snippet, the
// bubble (text and/or attachment chips), reaction pills, time + edited marker,
// and unsend on your own. All user content lands via textContent, never innerHTML.
function renderBubble(m, ctx) {
  const mine = !!m.uid && m.uid === ctx.me;
  const wrap = document.createElement("div");
  wrap.className = "chatapp-msg" + (mine ? " mine" : "");

  if (!mine && m.name) {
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

  if (m.text) {
    const bubble = document.createElement("div");
    bubble.className = "chatapp-bubble";
    bubble.textContent = m.text;
    wrap.appendChild(bubble);
  }

  // Attachment chips: the metadata rides inside the encrypted payload (name,
  // type, size) — enough to show what was sent. Fetching + decrypting the
  // bytes stays classic-feed machinery for now (parity roadmap).
  for (const a of m.attachments || []) {
    const chip = document.createElement("div");
    chip.className = "chatapp-att";
    const icon = document.createElement("span");
    icon.textContent = a.type && a.type.startsWith("image/") ? "📷" : "📎";
    const nm = document.createElement("span");
    nm.className = "chatapp-att-name";
    nm.textContent = a.name || (a.type && a.type.startsWith("image/") ? "Photo" : "File");
    chip.append(icon, nm);
    if (a.size) {
      const sz = document.createElement("span");
      sz.className = "chatapp-att-size";
      sz.textContent = formatBytes(a.size);
      chip.appendChild(sz);
    }
    wrap.appendChild(chip);
  }

  if (m.reactions && m.reactions.length) {
    const row = document.createElement("div");
    row.className = "chatapp-reactions";
    for (const r of m.reactions) {
      const pill = document.createElement("button");
      pill.type = "button";
      // "mine": the load-time flag, unless I toggled it this session (live
      // frames carry counts only, so local toggles are merged at render).
      const localKey = m.sid + " " + r.emoji;
      const isMine = myReactions.has(localKey) ? myReactions.get(localKey) : !!r.mine;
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
  // Unsend — the same server-enforced hard delete as the classic feed, through
  // the host bridge (the server re-verifies authorship; this is just UI).
  if (mine && host) {
    const del = document.createElement("button");
    del.type = "button";
    del.className = "chatapp-del";
    del.setAttribute("aria-label", "Delete");
    del.textContent = "🗑";
    del.onclick = () => {
      if (confirm("Delete this message for everyone? This can't be undone.")) host.del(ctx.threadId, m.sid);
    };
    meta.appendChild(del);
  }
  if (meta.childElementCount) wrap.appendChild(meta);

  return wrap;
}

// buildSkeleton constructs the once-per-mount frame: feed, typing line,
// composer, lab badge. Send emits a classic untyped { text } payload — the
// exact shape the classic composer sends (the transport adds name/ts/uid), so
// every client, lab or classic, renders it identically.
function buildSkeleton(el, ctx) {
  const root = document.createElement("div");
  root.className = "chatapp-root";

  const feed = document.createElement("div");
  feed.className = "chatapp-feed";

  const typingLine = document.createElement("div");
  typingLine.className = "chatapp-typing";

  const compose = document.createElement("form");
  compose.className = "chatapp-compose";
  const input = document.createElement("input");
  input.className = "chatapp-input";
  input.type = "text";
  input.placeholder = "Message";
  input.setAttribute("aria-label", "Message");
  const send = document.createElement("button");
  send.type = "submit";
  send.className = "chatapp-send";
  send.textContent = "Send";

  // Throttled typing beats while composing (8s expiry, like the classic feed's
  // beats); receivers expire them on their own, so no explicit stop is needed.
  let lastBeat = 0;
  input.oninput = () => {
    const now = Date.now();
    if (input.value && now - lastBeat > 4000) {
      lastBeat = now;
      ctx.emitEphemeral({ type: "chat.typing", expiry: 8 });
    }
  };

  compose.onsubmit = (ev) => {
    ev.preventDefault();
    const text = input.value.trim();
    if (!text) return;
    ctx.emit({ text }); // classic wire shape — no type, one protocol
    input.value = "";
    input.focus();
  };

  compose.append(input, send);

  const badge = document.createElement("div");
  badge.className = "chatapp-lab";
  badge.textContent = "chat-as-an-app lab · classic feed still available";

  root.append(feed, typingLine, compose, badge);
  el.appendChild(root);
  return root;
}
