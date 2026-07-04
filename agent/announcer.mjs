// The deploy announcer: a second, write-only bot identity ("Deploys") hosted by
// the sidecar. It polls the instance's embedded changelog (/api/changelog —
// release notes that ship inside the server binary) and posts entries it hasn't
// announced yet into every group/DM it's been added to. So a deploy announces
// itself: no operator machine, no GitHub, no extra service in the loop.
//
// Deliberately write-only: unlike agent.mjs it never fetches or decrypts a
// single message — it unwraps thread keys only to *encrypt* what it posts, and
// it makes no Claude API calls. "Deploys is in this group" means "it can post
// here", not "it reads this room".
//
// Identity + memory live next to the main bot's session (the /data disk):
//   LCHAT_ANNOUNCER_SESSION  (default: announcer-session.json beside this file)
//   LCHAT_ANNOUNCER_INVITE   (first boot only: fragment of an admin agent-invite)
// State (which entries have been announced) sits in <session>.state.json. On the
// very first run it baselines to the current changelog without posting, so a
// fresh announcer doesn't replay history — it announces what ships *after* it.
//
// Used two ways: agent.mjs imports startAnnouncer() (poll loop in the sidecar),
// and `node announcer.mjs` runs exactly one tick (provision if needed, check,
// post, exit) — handy for tests and cron-style setups.
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { importKey, encrypt, unwrapThreadKey, deriveInvite, generateUserKeypair } from "../web/static/crypto.js";
import { BASE, requireBase } from "./config.mjs";

const log = (m) => {
  try {
    fs.writeSync(1, `announcer: ${m}\n`);
  } catch {}
};

export const ANNOUNCER_NAME = process.env.LCHAT_ANNOUNCER_NAME || "Announcer";
const SESSION_PATH =
  process.env.LCHAT_ANNOUNCER_SESSION || fileURLToPath(new URL("./announcer-session.json", import.meta.url));
const STATE_PATH = `${SESSION_PATH}.state.json`;
const POLL_MS = Number(process.env.LCHAT_ANNOUNCE_POLL_MS) || 5 * 60 * 1000;

const readJSON = (p) => (fs.existsSync(p) ? JSON.parse(fs.readFileSync(p, "utf8")) : null);

// Announce our kind once so the UI badges us BOT — the announcer is deterministic
// (it never calls a model; it only decrypts thread keys to *encrypt* what it
// posts). Best-effort; retried on a later tick if it fails.
let kindDeclared = false;
async function declareBot(session) {
  if (kindDeclared) return;
  try {
    const r = await fetch(`${BASE}/api/bot-config`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ token: session.token, kind: "bot" }),
    });
    kindDeclared = r.ok;
  } catch (e) {
    log(`declareBot: ${e.message}`);
  }
}

// Provision the announcer's own identity from LCHAT_ANNOUNCER_INVITE (same
// claim flow as provision.mjs, separate session file). Returns null — quietly
// disabled — when there's neither a session nor an invite.
async function loadOrProvision() {
  const existing = readJSON(SESSION_PATH);
  if (existing) return existing;
  const T = process.env.LCHAT_ANNOUNCER_INVITE;
  if (!T) return null;
  const post = (path, body) =>
    fetch(`${BASE}${path}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    }).then((r) => r.json());
  const { id, claimSecret } = await deriveInvite(T);
  // Prove knowledge of the invite secret (claim_secret = preimage of claim_hash);
  // the announcer's label was set server-side when the admin minted the invite.
  const claim = await post(`/api/key-invite/${encodeURIComponent(id)}/claim`, { claim_secret: claimSecret });
  if (!claim.ok || !claim.token) throw new Error("couldn't claim the announcer invite (used or expired?)");
  const kp = await generateUserKeypair();
  await post("/api/pubkey", { token: claim.token, public_key: kp.publicKey });
  const session = { token: claim.token, name: ANNOUNCER_NAME, userPub: kp.publicKey, userPriv: kp.privateKey };
  fs.writeFileSync(SESSION_PATH, JSON.stringify(session, null, 2));
  log(`provisioned "${ANNOUNCER_NAME}"`);
  return session;
}

// One poll: fetch the changelog, post anything new to every group/DM we're in,
// remember what we've announced. Multiple new entries batch into one message.
export async function announceTick() {
  const session = await loadOrProvision();
  if (!session) return false;
  await declareBot(session);
  const api = (path) =>
    fetch(`${BASE}${path}${path.includes("?") ? "&" : "?"}token=${encodeURIComponent(session.token)}`).then((r) =>
      r.json()
    );

  const { entries = [] } = await api("/api/changelog");
  const state = readJSON(STATE_PATH);
  if (!state) {
    // First run: baseline silently so a new announcer doesn't replay history.
    fs.writeFileSync(STATE_PATH, JSON.stringify({ announced: entries.map((e) => e.id) }));
    log(`baselined at ${entries.length} entr${entries.length === 1 ? "y" : "ies"}`);
    return true;
  }
  const seen = new Set(state.announced || []);
  const fresh = entries.filter((e) => e.id && e.text && !seen.has(e.id));
  if (!fresh.length) return true;

  const text = `🚀 Just shipped:\n\n${fresh.map((e) => e.text).join("\n\n")}`;
  const { threads = [] } = await api("/api/threads");
  const targets = threads.filter((t) => t.wrapped && (t.kind === "group" || t.kind === "dm"));
  let ok = 0;
  for (const t of targets) {
    try {
      const key = await importKey(await unwrapThreadKey(t.wrapped, session.userPriv));
      const blob = await encrypt(key, { name: ANNOUNCER_NAME, text, ts: Date.now() });
      const r = await fetch(`${BASE}/api/messages?token=${encodeURIComponent(session.token)}`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ thread_id: t.id, blob }),
      });
      if (!r.ok) throw new Error(`server ${r.status}`);
      ok++;
    } catch (e) {
      log(`thread ${t.id}: ${e.message}`);
    }
  }
  // Mark announced even with zero targets: entries shipped while the bot sat in
  // no groups are old news by the time someone adds it — don't replay them.
  fresh.forEach((e) => seen.add(e.id));
  fs.writeFileSync(STATE_PATH, JSON.stringify({ announced: [...seen] }));
  log(`announced ${fresh.length} entr${fresh.length === 1 ? "y" : "ies"} to ${ok}/${targets.length} thread(s)`);
  return true;
}

// The sidecar's poll loop. Errors are logged and retried next tick — a failed
// poll must never take the main bot down with it.
export function startAnnouncer() {
  const tick = () =>
    announceTick()
      .then((enabled) => {
        if (!enabled) log("disabled (no session and no LCHAT_ANNOUNCER_INVITE)");
        return enabled;
      })
      .catch((e) => (log(`tick failed: ${e.message}`), true));
  tick().then((enabled) => {
    if (enabled) setInterval(() => tick(), POLL_MS);
  });
}

// CLI: run exactly one tick.
if (import.meta.url === `file://${process.argv[1]}`) {
  requireBase();
  const enabled = await announceTick();
  if (!enabled) {
    console.error("No announcer session and no LCHAT_ANNOUNCER_INVITE set.");
    process.exit(1);
  }
}
