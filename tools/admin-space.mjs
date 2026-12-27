// 🤖 admin-space.mjs <port> <lchat binary>: a space with things for an admin to
// see to, for `./tools/dev test admin`. The phone joins it as Aoife, an admin.
//
//   GET /link   Aoife's join link
//   GET /sql?q= reads the space's database, to see what a press did
//   GET /ask    somebody new asks to join
//
// The space and its data go when this ends (test/testservers.mjs).
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { startSpace } from "../test/testservers.mjs";
import * as C from "../web/static/crypto.js";
import { buildInviteFragment } from "../web/static/invite.js";

const [port, bin] = process.argv.slice(2);
const ADMIN = "admin-space-test";
const s = await startSpace(bin, { admin: ADMIN });
for (let i = 0; i < 100 && !(await fetch(s.url + "/api/version").catch(() => null)); i++) await new Promise((r) => setTimeout(r, 100));
const sql = (q) => execFileSync("sqlite3", [s.dir + "/space.db", ".timeout 3000", q], { encoding: "utf8" }).trim();
const post = async (p, body, bearer = ADMIN) => {
  const r = await fetch(s.url + p, { method: "POST", headers: { "Content-Type": "application/json", Authorization: "Bearer " + bearer }, body: JSON.stringify(body) });
  if (!r.ok) throw new Error(`${p}: ${r.status} ${await r.text()}`);
  return r.json();
};
const DAY = 86400, now = Math.floor(Date.now() / 1000);
const key = await C.generateKey(); // the space's own
const named = async (id, name) => sql(`UPDATE users SET label='', label_blob='${await C.encrypt(key.key, name)}' WHERE id='${id}'`);
const invite = async (more) => {
  const T = C.randomSecret(), d = await C.deriveInvite(T);
  const { user_id } = await post("/api/admin/key-invites", { id: d.id, label: "", wrapped: "", claim_hash: d.claimHash, ...(await more?.(d)) });
  return { T, d, id: user_id };
};
const member = async (name) => {
  const { d, id } = await invite();
  const { token } = await post(`/api/key-invite/${d.id}/claim`, { claim_secret: d.claimSecret });
  const kp = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: kp.publicKey });
  await named(id, name);
  return { id, token, kp };
};

await post("/api/admin/settings", { setup_complete: true });
await post("/api/admin/group", { name: "Harbour Choir", admin_name: "Aoife", admin_email: "hello@harbourchoir.example" });
await post("/api/group-description", { description: "Tuesdays at 7 in the old boathouse. Everyone sings." });
await fetch(s.url + "/api/admin/server-avatar?alt=A+harbour", { method: "POST", headers: { Authorization: "Bearer " + ADMIN }, body: readFileSync(new URL("../web/static/icon-512.png", import.meta.url)) });
const ben = await member("Ben"), chidi = await member("Chidi"), dara = await member("Dara"), finn = await member("Finn");
sql(`UPDATE users SET role='admin' WHERE id='${ben.id}'`);
sql(`UPDATE users SET invited_by='${ben.id}' WHERE id IN ('${chidi.id}','${finn.id}')`);

// Aoife: her key travels in her link, and the space knows her already, so what's
// sealed to the admins here can be sealed to her.
const you = await C.generateUserKeypair();
const aoife = await invite(async (d) => ({ grants_admin: true, wrapped: await C.encrypt(d.wrapKey, { pub: you.publicKey, priv: you.privateKey }) }));
sql(`UPDATE users SET role='admin', public_key='${you.publicKey}' WHERE id='${aoife.id}'`);
const grants = await Promise.all([[ben.id, ben.kp], [aoife.id, you]].map(async ([user_id, kp]) => ({ user_id, wrapped: await C.wrapThreadKey(key.b64, kp.publicKey) })));
await post("/api/instance-key", { token: ben.token, grants });
const chat = await C.generateKey();
const { thread_id } = await post("/api/threads", {
  token: ben.token, kind: "group", name_blob: await C.encrypt(chat.key, { name: "Rehearsals" }),
  members: [{ user_id: ben.id, wrapped: await C.wrapThreadKey(chat.b64, ben.kp.publicKey) }, { user_id: aoife.id, wrapped: await C.wrapThreadKey(chat.b64, you.publicKey) },
    // An older server only names the people an admin shares a chat with.
    ...await Promise.all((process.env.LCHAT_SERVER ? [finn, chidi, dara] : [finn]).map(async (m) => ({ user_id: m.id, wrapped: await C.wrapThreadKey(chat.b64, m.kp.publicKey) })))],
});

for (const [from, category] of [[dara, "spam"], [chidi, "harassment"]]) {
  const blob = await C.sealForPub(you.publicKey, { v: 1, category, text: "Third time this week.", reported: { uid: finn.id, name: "Finn" }, threadName: "Rehearsals", evidence: [{ name: "Finn", text: "Cheap concert tickets, message me" }] });
  await post("/api/reports", { token: from.token, reported_id: finn.id, thread_id: "", blobs: [{ admin_id: aoife.id, blob }] });
}
sql(`UPDATE reports SET thread_id='${thread_id}'`); // only somebody in it could have said so
const { id: link } = await post("/api/admin/join-links", { label: "Newsletter" }, ben.token);
const ask = async (link, name, note) => {
  const kp = await C.generateUserKeypair();
  await post(`/api/join-link/${link}/knock`, { public_key: kp.publicKey, blobs: [{ admin_id: aoife.id, blob: await C.sealForPub(you.publicKey, { v: 1, name, note }) }] });
};
for (const [name, note] of [["Grace", "I sang alto with the old choir."], ["Hugo", ""]]) {
  await ask(link, name, note);
  sql("UPDATE join_requests SET created_at = created_at - 60"); // the oldest is first
}
for (const [name, who] of [["Sopranos", [dara, finn]], ["Committee", [ben, chidi]]]) {
  const { id } = await post("/api/tiers", { token: ben.token, name });
  for (const m of who) await post(`/api/tiers/${id}/members`, { token: ben.token, user_id: m.id });
}
const isla = await invite();
await named(isla.id, "Isla");
await named(aoife.id, "Aoife");
sql(`UPDATE users SET created_at=${now - 3 * DAY} WHERE id='${isla.id}'`);

createServer(async (req, res) => {
  const at = new URL(req.url, "http://x");
  if (at.pathname === "/level") { // Ben puts himself in a level, in another app
    await post(`/api/tiers/${at.searchParams.get("id")}/members`, { token: ben.token, user_id: ben.id });
    return res.end();
  }
  if (at.pathname === "/ask") {
    const { id } = await post("/api/admin/join-links", { label: "Poster" }, ben.token);
    await ask(id, "Ivy", "");
    return res.end();
  }
  if (!["/link", "/sql"].includes(at.pathname)) return res.writeHead(404).end(); // the phone's home server, which isn't there
  res.end(at.pathname === "/link" ? `${s.url}/join/join#${buildInviteFragment(aoife.T, "Aoife")}` : sql(at.searchParams.get("q")));
}).listen(Number(port), "127.0.0.1");
