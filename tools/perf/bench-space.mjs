// 🤖 bench-space — the throwaway space the benches run against: a real lchat
// server on a free port with a temp DB, seeded THROUGH THE REAL PROTOCOL
// (members with encrypted profile photos, long group chats with links and
// photo attachments). Shared by `./tools/dev perf web` (web-switch.mjs) and
// `./tools/dev test macswitch` (mac-switch.mjs), so both surfaces are judged
// on the same chats.

import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync } from "node:fs";
import { createServer } from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { webcrypto } from "node:crypto";
if (!globalThis.crypto) globalThis.crypto = webcrypto;

import { encryptBytes, generateKey, wrapThreadKey } from "../../web/static/crypto.js";
import { provisionMember, createThread, postMessage, postJSON } from "../marketing-shots/demo-lib.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
export const ADMIN = "perf-bench-admin";

const freePort = () =>
  new Promise((res, rej) => {
    const s = createServer();
    s.listen(0, "127.0.0.1", () => {
      const { port } = s.address();
      s.close(() => res(port));
    });
    s.on("error", rej);
  });

export async function startServer(BIN, name = "Perf bench") {
  const dir = mkdtempSync(path.join(os.tmpdir(), "lchat-perf-"));
  const port = await freePort();
  const proc = spawn(BIN, [], {
    env: {
      ...process.env,
      LCHAT_DB: path.join(dir, "perf.db"),
      LCHAT_ADMIN_TOKEN: ADMIN,
      LCHAT_GROUP_NAME: name,
      LCHAT_SKIP_SETUP: "1",
      ADDR: `127.0.0.1:${port}`,
    },
    stdio: ["ignore", "ignore", "pipe"],
  });
  let log = "";
  proc.stderr.on("data", (d) => (log += d));
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try {
      if ((await fetch(`${base}/api/version`)).ok) return { base, proc, dir };
    } catch {}
    await new Promise((r) => setTimeout(r, 100));
  }
  proc.kill();
  throw new Error(`server did not start:\n${log.slice(-2000)}`);
}

// Members with photos (one shared instance key, granted to all), N group chats
// of everyone, messages in runs of 1–3 by one author so the feed has a real
// mix of sender headers and continuations.
export async function seedSpace(base, { members: N_MEMBERS = 12, threads: N_THREADS = 6, messages: N_MESSAGES = 300 } = {}) {
  const names = ["Cass", "Aoife", "Marcus", "Devi", "Niamh", "Tomás", "Priya", "Oisín", "Lena", "Kofi", "Mei", "Sam", "Ruth", "Ivo", "Zara", "Finn"];
  const members = [];
  for (let i = 0; i < N_MEMBERS; i++) {
    const name = names[i % names.length] + (i >= names.length ? ` ${i}` : "");
    // All admins: admins skip the per-user message brake, which a seed of
    // hundreds of messages a second would otherwise trip.
    members.push(await provisionMember(base, ADMIN, name, { grantsAdmin: true }));
  }
  const cass = members[0];
  const ik = await generateKey();
  const grants = [];
  for (const m of members) grants.push({ user_id: m.userId, wrapped: await wrapThreadKey(ik.b64, m.publicKey) });
  await postJSON(`${base}/api/instance-key`, { token: cass.token, grants });
  const photo = readFileSync(path.join(ROOT, "web/static/icon-192.png"));
  for (const m of members) {
    const enc = await encryptBytes(ik.key, new Uint8Array(photo));
    const up = await fetch(`${base}/api/upload?token=${encodeURIComponent(m.token)}`, { method: "POST", body: enc });
    const { id } = await up.json();
    await postJSON(`${base}/api/avatar`, { token: m.token, blob_id: id, alt_blob: "" });
  }
  const photoFor = async (th, m) => {
    const enc = await encryptBytes(th.key, new Uint8Array(photo));
    const up = await fetch(`${base}/api/upload?token=${encodeURIComponent(m.token)}&thread=${encodeURIComponent(th.threadId)}`, { method: "POST", body: enc });
    if (!up.ok) throw new Error(`photo upload ${up.status}`);
    return { id: (await up.json()).id, name: "photo.png", type: "image/png", w: 192, h: 192, size: photo.length };
  };
  const threads = [];
  const start = Date.now() - N_THREADS * N_MESSAGES * 60_000;
  let t = start;
  for (let ti = 0; ti < N_THREADS; ti++) {
    const name = `Chat ${ti + 1}`;
    const th = await createThread(base, name, cass, members);
    let author = 1;
    let firstId = 0;
    for (let i = 0; i < N_MESSAGES; i++) {
      if (i % (1 + (i % 3)) === 0) author = 1 + ((author + 3) % (members.length - 1));
      const last = i === N_MESSAGES - 1;
      // A link every so often, and one near the end: its preview card lands
      // AFTER the chat paints and grows the row (the bench answers /api/unfurl
      // itself, late) — the growth a first open has to absorb without moving.
      const link = i % 25 === 7 || i === N_MESSAGES - 3 ? ` https://example.test/${ti}/${i}` : "";
      const text = last ? `end of ${name}` : `message ${i} in ${name} — a line of ordinary chat text to wrap${link}`;
      // …and a photo now and then, one of them near the end: a real
      // encrypted attachment the clients have to fetch and decrypt.
      const extra = i % 20 === 13 || i === N_MESSAGES - 5 ? { attachments: [await photoFor(th, members[author])] } : {};
      const row = await postMessage(base, th, members[author], text, (t += 60_000), extra);
      if (!firstId) firstId = row.id;
    }
    threads.push({ name, marker: `end of ${name}`, th, firstId });
  }
  return { cass, threads };
}

