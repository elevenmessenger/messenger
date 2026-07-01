// One-shot announcer: post a message, as a bot member, to every thread the bot
// is in. Built for deploy announcements — the deploy workflow runs this after
// shipping, so groups that added the "Deploys" helper get a note about what
// changed.
//
// Deliberately write-only: unlike agent.mjs it never fetches or decrypts a
// single message — it holds thread keys only to *encrypt* the announcement, so
// the honest description of this bot is "can post here", not "reads this room".
// No Claude API, no WebSocket: plain HTTP posts (the server broadcasts + pushes).
//
//   LCHAT_BASE=https://test.luan.chat LCHAT_SESSION=~/.lchat/announcers/test.json \
//     node announce.mjs "Deployed: Helpers catalog — find bots under ➕ → Helpers"
import { importKey, encrypt, unwrapThreadKey } from "../web/static/crypto.js";
import { BASE, requireBase, loadSession } from "./config.mjs";

const text = process.argv.slice(2).join(" ").trim();
if (!text) {
  console.error('Usage: node announce.mjs "message" (with LCHAT_BASE and LCHAT_SESSION set)');
  process.exit(1);
}
requireBase();
const session = loadSession();
if (!session) {
  console.error("No session — provision the announcer first (see provision-announcer.sh).");
  process.exit(1);
}

const { threads = [] } = await fetch(`${BASE}/api/threads?token=${encodeURIComponent(session.token)}`).then((r) =>
  r.json()
);
// Groups it's been added to, plus DMs (a member who DMs the bot is subscribing
// personally). Its own notes-to-self thread is skipped.
const targets = threads.filter((t) => t.wrapped && (t.kind === "group" || t.kind === "dm"));
if (!targets.length) {
  console.log(`${BASE}: announcer is in no groups/DMs yet — nothing posted.`);
  process.exit(0);
}

let ok = 0;
for (const t of targets) {
  try {
    const key = await importKey(await unwrapThreadKey(t.wrapped, session.userPriv));
    const blob = await encrypt(key, { name: session.name, text, ts: Date.now() });
    const r = await fetch(`${BASE}/api/messages?token=${encodeURIComponent(session.token)}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ thread_id: t.id, blob }),
    });
    if (!r.ok) throw new Error(`server ${r.status}`);
    ok++;
  } catch (e) {
    console.error(`${BASE} thread ${t.id}: ${e.message}`);
  }
}
console.log(`${BASE}: announced to ${ok}/${targets.length} thread(s).`);
process.exit(ok ? 0 : 1);
