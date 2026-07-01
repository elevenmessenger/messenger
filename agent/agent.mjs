// The agent runtime. Behaves like a member's browser (chat.js), headless:
// connect the WebSocket, decrypt incoming messages with the thread key, ask
// Claude for a reply, encrypt it, and post it back. The lchat server only ever
// sees ciphertext; plaintext exists only here and at the Claude API.
import fs from "node:fs";
import http from "node:http";
import Anthropic from "@anthropic-ai/sdk";
import WebSocket from "ws";
import { importKey, encrypt, decrypt, unwrapThreadKey } from "../web/static/crypto.js";
import { BASE, WS_BASE, AGENT_NAME, MODEL, requireBase, loadSession } from "./config.mjs";
import { provision } from "./provision.mjs";
import { startAnnouncer } from "./announcer.mjs";

// Synchronous logging: async stdout to a pipe is buffered and lost if the
// container is killed (e.g. a failed health check), so write key lines with
// fs.writeSync so they always reach the logs.
const log = (m) => {
  try {
    fs.writeSync(1, `${m}\n`);
  } catch {}
};
process.on("uncaughtException", (e) => {
  log(`uncaughtException: ${e?.stack || e}`);
  process.exit(1);
});
process.on("unhandledRejection", (e) => {
  log(`unhandledRejection: ${e?.stack || e}`);
  process.exit(1);
});
log(`boot: ${AGENT_NAME} starting, base=${BASE}`);

requireBase();

// Health endpoint first (bind 0.0.0.0 explicitly for the platform health
// check), so the container is healthy while it provisions/connects.
const PORT = Number(process.env.PORT) || 8080;
http
  .createServer((_req, res) => {
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("ok\n");
  })
  .listen(PORT, "0.0.0.0", () => log(`health listening on :${PORT}`));

// On a fresh host (empty disk) with an invite in env, self-provision on boot.
let session = loadSession();
if (!session && process.env.LCHAT_INVITE) {
  log("no session; provisioning from LCHAT_INVITE…");
  try {
    session = await provision(process.env.LCHAT_INVITE);
    log(`provisioned "${session.name}"`);
  } catch (e) {
    log(`provision failed: ${e?.message || e}`);
    process.exit(1);
  }
}
if (!session) {
  log("no session — set LCHAT_INVITE (or run provision)");
  process.exit(1);
}

const claude = new Anthropic(); // reads ANTHROPIC_API_KEY from the environment

// A non-overridable safety + app-awareness preamble is always applied. The
// persona, model, and reference docs come from the console-managed bot config
// (see /api/bot-config), falling back to env then a friendly default.
const SAFETY =
  `You are ${AGENT_NAME}, an AI assistant and a member of lchat — a small, private, ` +
  `end-to-end encrypted group chat; the server and its operator can't read messages, ` +
  `and that privacy is the whole point of the app. You are one participant among the people here. ` +
  `You may be in a one-to-one DM or in a group; in a group you're brought in when someone mentions you by name. ` +
  `You can only take part in the conversation — no reminders, notifications, files, or web access — ` +
  `so never promise to do those things; if asked, say you can't yet. ` +
  `This chat may include children: always be kind and age-appropriate, and never say anything scary, adult, or unsafe. ` +
  `Each message is prefixed with the sender's name — reply naturally and don't prefix your own name.`;
const DEFAULT_PERSONA = "Keep replies short, warm, and easy to read.";

let persona = process.env.LCHAT_SYSTEM || DEFAULT_PERSONA;
let model = MODEL; // env LCHAT_MODEL || claude-opus-4-8; overridden by console config
let docs = "";

function systemPrompt() {
  let s = `${SAFETY}\n\n${persona}`;
  if (docs) s += `\n\nAlways keep this reference in mind:\n${docs}`;
  return s;
}

const keys = new Map(); // threadId -> { key: CryptoKey, kind: "dm"|"group"|"self" }
const cursors = new Map(); // threadId -> last message id we've processed

const api = (path) =>
  fetch(`${BASE}${path}${path.includes("?") ? "&" : "?"}token=${encodeURIComponent(session.token)}`).then((r) =>
    r.json()
  );

const maxId = (messages) => messages.reduce((m, x) => Math.max(m, x.id || 0), 0);

// Fetch our threads and cache the (unwrapped) key for any we don't hold yet. A
// newly-seen thread's cursor starts at its latest message, so we never reply to
// history — only to messages that arrive after we become aware of it.
async function loadThreads() {
  const { threads = [] } = await api("/api/threads");
  for (const t of threads) {
    if (!t.wrapped || keys.has(t.id)) continue;
    try {
      const raw = await unwrapThreadKey(t.wrapped, session.userPriv);
      keys.set(t.id, { key: await importKey(raw), kind: t.kind });
      const { messages = [] } = await api(`/api/messages?thread=${encodeURIComponent(t.id)}&limit=1`);
      cursors.set(t.id, maxId(messages));
    } catch (e) {
      log(`load thread ${t.id}: ${e.message}`);
    }
  }
}

// Pull console-managed config (persona / model / reference docs) for this bot and
// apply it over the env/defaults. Re-fetched on reconnect so admin edits take effect.
async function loadConfig() {
  try {
    const c = await api("/api/bot-config");
    if (c && typeof c === "object") {
      persona = c.system_prompt || process.env.LCHAT_SYSTEM || DEFAULT_PERSONA;
      model = c.model || MODEL;
      docs = c.docs || "";
    }
  } catch (e) {
    log(`loadConfig: ${e.message}`);
  }
}

// DMs to the bot: always answer. Groups: only when @mentioned by name.
function wantsReply(kind, text) {
  if (kind === "dm") return true;
  return new RegExp(`(^|[^a-z0-9])@?${AGENT_NAME}\\b`, "i").test(text || "");
}

// Build the Claude message list from recent thread history (already includes the
// triggering message, since the server stores before it broadcasts).
async function buildContext(threadId, key) {
  const { messages = [] } = await api(`/api/messages?thread=${encodeURIComponent(threadId)}&limit=30`);
  const out = [];
  for (const m of messages) {
    let p;
    try {
      p = await decrypt(key, m.blob);
    } catch {
      continue; // e.g. a message from before we held the key
    }
    if (!p.text) continue;
    // Self-identity is AGENT_NAME (config), not the name frozen into the session
    // file at provision time — so renaming a bot is an env change + roster
    // relabel, no re-provision. Messages posted under an old name read as
    // other-people context, which is the honest thing anyway.
    const mine = p.name === AGENT_NAME;
    out.push({ role: mine ? "assistant" : "user", content: mine ? p.text : `${p.name}: ${p.text}` });
  }
  // The API requires the first turn to be `user`.
  while (out.length && out[0].role === "assistant") out.shift();
  return out;
}

async function reply(threadId, entry) {
  sendTyping(threadId, entry.key); // best-effort "…is typing" hint
  const context = await buildContext(threadId, entry.key);
  let text;
  try {
    const r = await claude.messages.create({
      model,
      max_tokens: 1024,
      system: systemPrompt(),
      thinking: { type: "adaptive" },
      messages: context.length ? context : [{ role: "user", content: "Say hello." }],
    });
    text = r.content
      .filter((b) => b.type === "text")
      .map((b) => b.text)
      .join("")
      .trim();
  } catch (e) {
    console.error("Claude error:", e.message);
    return;
  }
  if (!text) return;
  send({ type: "msg", thread_id: threadId, blob: await encrypt(entry.key, { name: AGENT_NAME, text, ts: Date.now() }) });
}

async function sendTyping(threadId, key) {
  try {
    // Same shape chat.js emits (see hub.go's "typing" relay).
    send({ type: "typing", thread_id: threadId, blob: await encrypt(key, { type: "typing", name: AGENT_NAME, expiry: 15 }) });
  } catch {}
}

// ---- WebSocket with reconnect + a small outbound queue -------------------
let ws;
let backoff = 1000;
let ping; // keepalive timer (the server closes idle sockets ~60s; it ignores "ping")
const queue = [];

function send(obj) {
  const data = JSON.stringify(obj);
  if (ws && ws.readyState === WebSocket.OPEN) ws.send(data);
  else queue.push(data);
}

function connect() {
  // `ws` sends no Origin header, so it passes the server's same-origin check.
  ws = new WebSocket(`${WS_BASE}/ws?token=${encodeURIComponent(session.token)}`);
  ws.on("open", async () => {
    backoff = 1000;
    log(`connected to ${BASE}`);
    clearInterval(ping);
    ping = setInterval(() => {
      try {
        if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "ping" }));
      } catch {}
    }, 30000);
    await loadConfig();
    await loadThreads();
    await catchUp();
    for (const d of queue.splice(0)) ws.send(d);
  });
  ws.on("message", (data) => onFrame(data).catch((e) => log(`frame: ${e.message}`)));
  ws.on("error", (e) => log(`WS error: ${e.message}`));
  ws.on("close", () => {
    clearInterval(ping);
    log(`disconnected; reconnecting in ${backoff}ms`);
    setTimeout(connect, backoff);
    backoff = Math.min(backoff * 2, 30000);
  });
}

// Decrypt one message, advance the thread cursor, and reply if it's for us.
async function processMsg(threadId, id, blob) {
  const entry = keys.get(threadId);
  if (!entry) return;
  cursors.set(threadId, Math.max(cursors.get(threadId) || 0, id || 0));
  let p;
  try {
    p = await decrypt(entry.key, blob);
  } catch {
    return;
  }
  if (p.name === AGENT_NAME) return; // our own message, echoed back
  if (!wantsReply(entry.kind, p.text)) return;
  await reply(threadId, entry);
}

async function onFrame(data) {
  let f;
  try {
    f = JSON.parse(data);
  } catch {
    return;
  }
  if (f.type !== "msg" || !f.thread_id) return; // ignore reactions/edits/typing/etc.
  if (!keys.has(f.thread_id)) await loadThreads(); // a thread we were just added to
  await processMsg(f.thread_id, f.id, f.blob);
}

// On (re)connect, catch up on anything that arrived while disconnected, so a
// message sent during a reconnect blip still gets a reply. Cursors start at each
// thread's latest on first sight, so the initial connect backfills nothing.
async function catchUp() {
  for (const threadId of keys.keys()) {
    const after = cursors.get(threadId) || 0;
    try {
      const { messages = [] } = await api(`/api/messages?thread=${encodeURIComponent(threadId)}&after=${after}`);
      for (const m of messages) await processMsg(threadId, m.id, m.blob);
    } catch (e) {
      log(`catchUp ${threadId}: ${e.message}`);
    }
  }
}

// On first start the agent only reacts to messages that arrive after boot
// (cursors start at each thread's latest, so no backlog is answered). On a
// reconnect it catches up on anything missed during the gap (see catchUp).
await loadConfig();
await loadThreads();
connect();

// The deploy announcer rides in the same process as its own write-only identity
// (see announcer.mjs). No-op unless its session or LCHAT_ANNOUNCER_INVITE exists.
startAnnouncer();
