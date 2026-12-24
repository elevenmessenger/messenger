// 🤖 admin-banner-spaces.mjs <port> <lchat binary>: two spaces with the same
// name, for `./tools/dev test adminbanner`. The phone joins both as an admin.
//
//   GET /links          a join link for each space
//   GET /banner?space=N&kind=notes|report
//                       the push space N would send to this phone (what
//                       internal/apns builds), and the words of its note
//
// The spaces and their data go when this ends (test/testservers.mjs).
import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { startSpace } from "../test/testservers.mjs";
import * as C from "../web/static/crypto.js";
import { buildInviteFragment } from "../web/static/invite.js";

const [port, bin] = process.argv.slice(2);
const ADMIN = "admin-banner-test", NAME = "Choir";
const sql = (space, q) => execFileSync("sqlite3", [space.dir + "/space.db", ".timeout 3000", q], { encoding: "utf8" }).trim();

async function space(chat) {
  const s = await startSpace(bin, { admin: ADMIN });
  for (let i = 0; i < 100 && !(await fetch(s.url + "/api/version").catch(() => null)); i++) await new Promise((r) => setTimeout(r, 100));
  const post = async (p, body) => {
    const r = await fetch(s.url + p, { method: "POST", headers: { "Content-Type": "application/json", Authorization: "Bearer " + ADMIN }, body: JSON.stringify(body) });
    if (!r.ok) throw new Error(`${p}: ${r.status} ${await r.text()}`);
    return r.json();
  };
  const invite = async (more) => {
    const T = C.randomSecret(), d = await C.deriveInvite(T);
    const made = await post("/api/admin/key-invites", { id: d.id, wrapped: "", claim_hash: d.claimHash, ...(await more?.(d)) });
    return { T, d, user: made.user_id };
  };
  await post("/api/admin/settings", { group_name: NAME, setup_complete: true });

  // Somebody already there, and one chat to know the space by.
  const them = await C.generateUserKeypair(), you = await C.generateUserKeypair();
  const first = await invite();
  const { token } = await post(`/api/key-invite/${first.d.id}/claim`, { claim_secret: first.d.claimSecret });
  await post("/api/pubkey", { token, public_key: them.publicKey });
  const yours = await invite(async (d) => ({ grants_admin: true, wrapped: await C.encrypt(d.wrapKey, { pub: you.publicKey, priv: you.privateKey }) }));
  const key = await C.generateKey();
  await post("/api/threads", {
    token, kind: "group", name_blob: await C.encrypt(key.key, { name: chat }),
    members: [{ user_id: first.user, wrapped: await C.wrapThreadKey(key.b64, them.publicKey) }, { user_id: yours.user, wrapped: await C.wrapThreadKey(key.b64, you.publicKey) }],
  });
  return { ...s, token, you: yours.user, link: `${s.url}/join/join#${buildInviteFragment(yours.T, "Sam")}` };
}

const spaces = [await space("Altos"), await space("Tenors")];
createServer(async (req, res) => {
  const at = new URL(req.url, "http://x"), s = spaces[at.searchParams.get("space") || 0];
  let out = { links: spaces.map((s) => s.link) };
  if (at.pathname === "/banner") {
    const mark = sql(s, `SELECT substr(token_hash, 1, 16) FROM device_tokens WHERE user_id = '${s.you}' ORDER BY rowid DESC LIMIT 1`);
    const { entries } = await (await fetch(s.url + "/api/changelog?token=" + s.token)).json();
    const kind = at.searchParams.get("kind"), note = entries.sort((a, b) => (a.id < b.id ? -1 : 1)).at(-2);
    out = kind === "notes"
      ? { push: { title: "What's new in " + NAME, changelog: true, kind, space: mark, note: note.id }, words: note.text.replace(/^🤖\s+/u, "").split(/[\n`*_[]/)[0].slice(0, 40).trim() }
      : { push: { title: "New report", changelog: true, kind, space: mark }, words: "" };
  }
  res.setHeader("Content-Type", "application/json");
  res.end(JSON.stringify(out));
}).listen(Number(port), "127.0.0.1");
