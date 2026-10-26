// The dev agent: a normal E2EE member that, when addressed in its control
// thread(s), runs a coding agent (Claude Agent SDK) against a fresh git worktree
// and opens a PR — optionally deploying that branch to the throwaway instance. It
// joins ONLY the thread(s) it's added to; it never reads other conversations, and
// its powers (push, deploy) live in its own env, never on the lchat server.
// Chat plumbing mirrors agent/runtime.mjs. See docs/dev-agent.md.
import fs from "node:fs";
import http from "node:http";
import { execFile } from "node:child_process";
import WebSocket from "ws";
import { importKey, encrypt, decrypt, decryptBytes, unwrapThreadKey } from "../web/static/crypto.js";
import * as cfg from "./config.mjs";
import { provision } from "./provision.mjs";
import { runFeature, deployToTest, triage } from "./runner.mjs";

// Synchronous logging: async stdout is buffered and lost if the container is
// killed, so key lines go through fs.writeSync (matches agent/agent.mjs).
const log = (m) => {
  try {
    fs.writeSync(1, `${m}\n`);
  } catch {}
};
// Log and keep running — do NOT exit. A stray async error (a flaky fetch, a
// dropped edit during WS churn) must not take the whole bot down: exiting mid-run
// orphans the Agent SDK subprocess it spawned and freezes the user's status line.
process.on("uncaughtException", (e) => log(`uncaughtException: ${e?.stack || e}`));
process.on("unhandledRejection", (e) => log(`unhandledRejection: ${e?.stack || e}`));

cfg.requireBase();
log(`boot: dev agent "${cfg.NAME}" -> ${cfg.BASE}  (deploy ${cfg.ALLOW_DEPLOY ? "ON" : "off"}, repo ${cfg.REPO_DIR})`);

// Reap any Agent SDK subprocess orphaned by a previous crash/restart — it keeps
// running against a dead parent and freezes the last status message otherwise.
// Safe on boot: this process hasn't spawned a build yet, so any match is a stray.
try {
  execFile("pkill", ["-9", "-f", "claude-agent-sdk"], () => {});
} catch {}

// Health endpoint first (bind 0.0.0.0 for the platform check; harmless locally).
const PORT = Number(process.env.PORT) || 8080;
http
  .createServer((_req, res) => {
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("ok\n");
  })
  .listen(PORT, "0.0.0.0", () => log(`health on :${PORT}`));

// --- identity/session ---
const loadSession = () => (fs.existsSync(cfg.SESSION_PATH) ? JSON.parse(fs.readFileSync(cfg.SESSION_PATH, "utf8")) : null);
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
  log("no session — set LCHAT_INVITE to a fresh agent invite #fragment (see devagent/README.md)");
  process.exit(1);
}

// --- state ---
const keys = new Map(); // threadId -> { key, kind }
const cursors = new Map(); // threadId -> last processed message id
const busy = new Set(); // threadIds with a request in flight (one at a time each)
const lastBuild = new Map(); // threadId -> { branch, url } (what "deploy to test" ships)

const get = (p) =>
  fetch(`${cfg.BASE}${p}${p.includes("?") ? "&" : "?"}token=${encodeURIComponent(session.token)}`).then((r) => r.json());
const maxId = (ms) => ms.reduce((m, x) => Math.max(m, x.id || 0), 0);

// Cache the (unwrapped) key for any thread we're a member of and haven't seen.
// A new thread's cursor starts at its latest message, so we never act on history
// — only on messages that arrive after we're aware of it.
async function loadThreads() {
  const { threads = [] } = await get("/api/threads");
  for (const t of threads) {
    if (!t.wrapped || keys.has(t.id)) continue;
    if (cfg.PIN_THREAD && t.id !== cfg.PIN_THREAD) continue; // optional single-thread pin
    try {
      const raw = await unwrapThreadKey(t.wrapped, session.userPriv);
      keys.set(t.id, { key: await importKey(raw), kind: t.kind });
      const { messages = [] } = await get(`/api/messages?thread=${encodeURIComponent(t.id)}&limit=1`);
      cursors.set(t.id, maxId(messages));
    } catch (e) {
      log(`load thread ${t.id}: ${e.message}`);
    }
  }
}

// DM: always. Group: explicit @Name only — dev requests should be deliberate, so
// there's no bare-name classifier like the chat bot has.
const mentionRe = new RegExp(`(^|[^a-z0-9])@${cfg.NAME}\\b`, "i");
const addressed = (kind, text) => kind === "dm" || mentionRe.test(text || "");
const stripMention = (t) => (t || "").replace(new RegExp(`(^|[^a-z0-9])@${cfg.NAME}\\b`, "ig"), "$1").trim();
const isDeploy = (t) => /\bdeploy\b/i.test(t) && /\btest\b/i.test(t);

async function post(threadId, text) {
  const entry = keys.get(threadId);
  if (!entry) return;
  send({ type: "msg", thread_id: threadId, blob: await encrypt(entry.key, { name: cfg.NAME, text, ts: Date.now() }) });
}
async function typing(threadId) {
  const entry = keys.get(threadId);
  if (!entry) return;
  try {
    send({ type: "typing", thread_id: threadId, blob: await encrypt(entry.key, { type: "typing", name: cfg.NAME, expiry: 15 }) });
  } catch {}
}

// Pull image attachments out of a message payload, fetch the ciphertext blobs,
// and decrypt them with the thread key — same path the web client uses, so the
// server only ever served opaque bytes. Returns [{ mediaType, data(b64), name }].
async function extractImages(key, attachments) {
  const out = [];
  for (const a of attachments || []) {
    if (out.length >= cfg.IMAGE_MAX) break;
    if (!a || typeof a.type !== "string" || !a.type.startsWith("image/") || !a.id) continue;
    try {
      const res = await fetch(`${cfg.BASE}/api/blob/${encodeURIComponent(a.id)}?token=${encodeURIComponent(session.token)}`);
      if (!res.ok) continue;
      const bytes = await decryptBytes(key, new Uint8Array(await res.arrayBuffer()));
      out.push({ mediaType: a.type, data: Buffer.from(bytes).toString("base64"), name: a.name || "image" });
    } catch (e) {
      log(`image ${a.id}: ${e.message}`);
    }
  }
  return out;
}

// Recent thread history as context for follow-ups ("try again", "also do X").
// Returns a transcript (capped lines) and the images to use: the current
// message's, or — if it has none — the most recent screenshot posted earlier, so
// "try again" keeps the last screenshot in play.
async function gatherContext(threadId, key, currentImages) {
  let messages = [];
  try {
    ({ messages = [] } = await get(`/api/messages?thread=${encodeURIComponent(threadId)}&limit=${cfg.HISTORY}`));
  } catch {}
  const transcript = [];
  for (const m of messages) {
    let p;
    try {
      p = await decrypt(key, m.blob);
    } catch {
      continue;
    }
    const text = (p.text || "").trim();
    const imgs = (p.attachments || []).filter((a) => a && typeof a.type === "string" && a.type.startsWith("image/")).length;
    if (!text && !imgs) continue;
    const who = p.name === cfg.NAME ? cfg.NAME : p.name || "user";
    transcript.push(`${who}: ${text.slice(0, 300)}${imgs ? ` [${imgs} image${imgs > 1 ? "s" : ""}]` : ""}`);
  }
  let images = currentImages;
  if (!images.length) {
    for (let i = messages.length - 1; i >= 0; i--) {
      let p;
      try {
        p = await decrypt(key, messages[i].blob);
      } catch {
        continue;
      }
      const imgs = await extractImages(key, p.attachments);
      if (imgs.length) {
        images = imgs;
        break;
      }
    }
  }
  return { transcript, images };
}

// Post via HTTP so we get the server-assigned id back — needed to then edit the
// message in place. Regular replies use the WS post() above; only the live status
// line needs the id.
async function postForId(threadId, text) {
  const entry = keys.get(threadId);
  if (!entry) return null;
  try {
    const blob = await encrypt(entry.key, { name: cfg.NAME, text, ts: Date.now() });
    const res = await fetch(`${cfg.BASE}/api/messages?token=${encodeURIComponent(session.token)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ thread_id: threadId, blob }),
    });
    if (!res.ok) return null;
    return (await res.json().catch(() => ({}))).id ?? null;
  } catch (e) {
    log(`postForId: ${e.message}`);
    return null;
  }
}

async function editMsg(threadId, id, text) {
  const entry = keys.get(threadId);
  if (!entry || !id) return;
  try {
    send({ type: "edit", thread_id: threadId, message_id: id, blob: await encrypt(entry.key, { name: cfg.NAME, text, ts: Date.now() }) });
  } catch {}
}

// A live "status" line the agent updates while it works — ONE message, edited in
// place (Claude-Code style) rather than spamming the thread: a rotating gerund +
// elapsed time + the latest thing it's doing. Edits are author-only and bounded
// by the server's 15-min edit window, so finish() posts a fresh message if we're
// near that edge, ensuring the result always lands.
const GERUNDS = [
  "Spelunking", "Percolating", "Reticulating", "Rummaging", "Noodling",
  "Excavating", "Untangling", "Wrangling", "Cogitating", "Tinkering",
  "Foraging", "Puzzling", "Marinating", "Scheming", "Whittling",
  "Delcambring",
];
const oneLine = (t) =>
  ((t || "").split("\n").find((l) => l.trim()) || "").replace(/[*_`#>]/g, "").trim().slice(0, 140);

function makeStatus(threadId, emoji = "🛠️") {
  const start = Date.now();
  let id = null;
  let latest = "";
  let tick = 0;
  const elapsed = () => {
    const s = Math.round((Date.now() - start) / 1000);
    return s < 60 ? `${s}s` : `${Math.floor(s / 60)}m${String(s % 60).padStart(2, "0")}s`;
  };
  const render = () => `${emoji} ${GERUNDS[tick % GERUNDS.length]}… (${elapsed()})${latest ? `\n${latest}` : ""}`;
  return {
    async begin(initial) {
      latest = oneLine(initial);
      id = await postForId(threadId, render());
    },
    note(text) {
      const l = oneLine(text);
      if (l) latest = l;
    },
    async pulse() {
      tick++;
      await editMsg(threadId, id, render());
    },
    async finish(text) {
      // Past the edit window an edit is silently dropped — post fresh instead so
      // the result never vanishes.
      if (id && Date.now() - start < 13.5 * 60 * 1000) await editMsg(threadId, id, text);
      else await post(threadId, text);
    },
  };
}

// One run at a time per thread, but follow-ups QUEUE instead of being dropped:
// send "do X" then "also do Y" and it works them in order.
const pending = new Map(); // threadId -> [{ instruction, images }] waiting to run

function enqueue(threadId, instruction, images) {
  const q = pending.get(threadId) || [];
  if (q.length >= cfg.QUEUE_MAX) {
    post(threadId, `I've got ${q.length} queued already — let me catch up before adding more.`);
    return;
  }
  q.push({ instruction, images });
  pending.set(threadId, q);
  if (busy.has(threadId)) {
    // A run is already in flight for this thread — this one waits its turn.
    post(threadId, `Queued — I'll start it after the current run${q.length > 1 ? ` (${q.length} waiting)` : ""}.`);
    return;
  }
  drain(threadId);
}

async function drain(threadId) {
  busy.add(threadId);
  try {
    const q = pending.get(threadId);
    while (q && q.length) {
      const { instruction, images } = q.shift();
      try {
        await runOne(threadId, instruction, images);
      } catch (e) {
        log(`runOne error: ${e?.stack || e}`);
        try {
          await post(threadId, `Something went wrong: ${e.message}`);
        } catch {}
      }
    }
  } finally {
    busy.delete(threadId);
    pending.delete(threadId);
  }
}

// Handle a single request end to end (deploy / chat / build). Context is gathered
// HERE — at run time — so a queued item sees the result of the run before it.
async function runOne(threadId, instruction, currentImages = []) {
  const entry = keys.get(threadId);
  if (!entry) return;
  const { transcript, images } = await gatherContext(threadId, entry.key, currentImages);

  // --- Deploy the last built branch to the throwaway instance ---
  if (isDeploy(instruction)) {
    if (!cfg.ALLOW_DEPLOY) {
      await post(threadId, "Deploy isn't enabled on this dev agent.");
      return;
    }
    const b = lastBuild.get(threadId);
    if (!b) {
      await post(threadId, "Build something first — I deploy the last branch I opened a PR for here.");
      return;
    }
    const status = makeStatus(threadId, "🚀");
    await status.begin(`Deploying ${b.branch} to ${cfg.TEST_HOST}…`);
    const beat = setInterval(() => { typing(threadId); status.pulse().catch(() => {}); }, 9000);
    try {
      const r = await deployToTest(b.branch, { onProgress: (l) => { status.note(l); log(`[deploy] ${l}`); } });
      await status.finish(`✅ Live at https://${r.host} — try it on your phone.`);
    } catch (e) {
      await status.finish(`Deploy failed: ${e.message}`);
    } finally {
      clearInterval(beat);
    }
    return;
  }

  // --- An image with no words is ambiguous — acknowledge it and ask ---
  if (images.length && !instruction) {
    await post(threadId, 'I can see the screenshot — tell me what to do with it (e.g. "make the header match this" or "fix the bug shown here").');
    return;
  }

  // --- Intake: chat vs build (skip triage when images are present) ---
  if (!images.length) {
    await typing(threadId);
    let decision;
    try {
      decision = await triage(instruction, transcript);
    } catch (e) {
      log(`triage error: ${e.message}`);
      decision = { build: false, reply: 'Tell me what to build, e.g. "add a dark-mode toggle to the composer".' };
    }
    if (!decision.build) {
      await post(threadId, decision.reply || 'Tell me what to build, e.g. "add a dark-mode toggle to the composer".');
      return;
    }
  }

  // --- Build: one live status line, edited in place, then the result ---
  const shot = images.length ? ` (looking at ${images.length} screenshot${images.length > 1 ? "s" : ""})` : "";
  const status = makeStatus(threadId);
  await status.begin(`On it${shot} — reading the code…`);
  const beat = setInterval(() => { typing(threadId); status.pulse().catch(() => {}); }, 9000);
  let r;
  try {
    r = await runFeature(instruction, {
      images,
      transcript,
      onProgress: (t) => { status.note(t); log(`[agent] ${t.slice(0, 200)}`); },
    });
  } finally {
    clearInterval(beat);
  }
  const tail = cfg.ALLOW_DEPLOY ? '\n\nSay "deploy to test" to preview it live.' : "";
  if (r.ok) {
    lastBuild.set(threadId, { branch: r.branch, url: r.url });
    await status.finish(`✅ Opened PR: ${r.url}\n\n${r.summary}${tail}`);
  } else if (r.reason === "no-changes") {
    await status.finish(`I looked into it but didn't change any code:\n\n${r.summary || "(no output)"}`);
  } else if (r.reason === "timeout") {
    await status.finish(
      `⏱️ I hit my time limit (${Math.round(cfg.RUN_TIMEOUT_MS / 60000)} min) and stopped — no PR. ` +
        `The task may be too big, or I got stuck; try narrowing it or pointing me at the specific file/change.`
    );
  } else if (r.reason === "error") {
    await status.finish(`I ran into an error and stopped:\n\n${r.summary || "(no output)"}`);
  } else {
    await status.finish(`I made changes but couldn't open a PR (${r.reason}):\n\n${r.summary || "(no output)"}`);
  }
}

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
  if (p.name === cfg.NAME) return; // our own message echoed back
  // DM: always addressed. Group: needs @Name in the text — so an image-only
  // group message won't trigger (mention it with words there); image-only DMs do.
  if (!addressed(entry.kind, p.text)) return;
  const currentImages = await extractImages(entry.key, p.attachments);
  const instruction = stripMention(p.text);
  if (!instruction && !currentImages.length) {
    await post(threadId, 'Tell me what to build, e.g. "add a dark-mode toggle to the composer" — or paste a screenshot with a request.');
    return;
  }
  // Queue it — one run at a time per thread, follow-ups wait their turn. Context
  // is gathered when the item actually starts (runOne), so a queued request sees
  // the outcome of the run ahead of it.
  enqueue(threadId, instruction, currentImages);
}

// --- WebSocket with reconnect (mirrors agent/runtime.mjs). We deliberately do
// NOT backfill missed messages on reconnect — replaying a queued build request
// after a blip could rebuild something unexpectedly. Only live messages act. ---
let ws;
let backoff = 1000;
let ping;
const queue = [];
function send(obj) {
  const d = JSON.stringify(obj);
  if (ws && ws.readyState === WebSocket.OPEN) ws.send(d);
  else queue.push(d);
}
function connect() {
  ws = new WebSocket(`${cfg.WS_BASE}/ws?token=${encodeURIComponent(session.token)}`);
  ws.on("open", async () => {
    backoff = 1000;
    log(`connected to ${cfg.BASE}`);
    clearInterval(ping);
    ping = setInterval(() => {
      try {
        if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "ping" }));
      } catch {}
    }, 30000);
    await loadThreads();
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
async function onFrame(data) {
  let f;
  try {
    f = JSON.parse(data);
  } catch {
    return;
  }
  if (f.type !== "msg" || !f.thread_id) return; // ignore reactions/edits/typing
  if (!keys.has(f.thread_id)) await loadThreads(); // a thread we were just added to
  await processMsg(f.thread_id, f.id, f.blob);
}

connect();
