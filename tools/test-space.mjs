// 🤖 test-space.mjs: a real space with somebody in it, for looking at what the
// apps show when a space signs that person out (./tools/dev test locked). A
// throwaway server, with chats sent through the real protocol.
import { rmSync } from "node:fs";
import { connect, createServer } from "node:net";
import { encrypt, generateKey, wrapThreadKey } from "../web/static/crypto.js";
import { adminHeaders, createThread, postJSON, postMessage, provisionMember } from "./marketing-shots/demo-lib.mjs";
import { ADMIN, startServer } from "./perf/bench-space.mjs";

export async function testSpace(bin) {
  const { base: real, proc, dir } = await startServer(bin, "Choir");
  // What the apps talk to, so a test can cut them off or answer for the space.
  const open = new Set();
  let instead; // undefined: the space itself. "": nobody. Anything else: sent back whatever is asked.
  const door = createServer((app) => {
    open.add(app.on("error", () => {}).on("close", () => open.delete(app)));
    if (instead === "") return app.destroy();
    if (instead) return app.once("data", () => app.end(instead));
    const space = connect(new URL(real).port, "127.0.0.1").on("error", () => app.destroy());
    app.pipe(space).pipe(app);
    app.on("close", () => space.destroy());
  });
  await new Promise((done) => door.listen(0, "127.0.0.1", done));
  const base = `http://127.0.0.1:${door.address().port}`;
  const answer = (what) => { instead = what; for (const s of open) s.destroy(); };
  const ik = await generateKey(), chats = [];

  // Somebody new to the space: the instance key, a name, and every chat.
  async function join(name, by) {
    const m = await provisionMember(base, ADMIN, name);
    await postJSON(`${base}/api/instance-key`, { token: (by || m).token, grants: [{ user_id: m.userId, wrapped: await wrapThreadKey(ik.b64, m.publicKey) }] });
    await postJSON(`${base}/api/label`, { token: m.token, label_blob: await encrypt(ik.key, name) });
    return m;
  }
  const ada = await join("Ada");
  let sam = await join("Sam", ada);
  let ts = Date.now() - 3_600_000;
  for (const [name, ...said] of [["Rota", [ada, "Sam on doors"]], ["Basses", [ada, "Rehearsal at seven"], [sam, "I will bring cake"]]]) {
    const chat = await createThread(base, name, ada, [ada, sam]);
    for (const [who, text] of said) await postMessage(base, chat, who, text, (ts += 60_000));
    chats.push({ ...chat, name });
  }
  const instance = () => ({ origin: base, deviceToken: sam.token, screenName: "Sam", userPub: sam.publicKey, userPriv: sam.privateKey, myUserId: sam.userId, groupName: "Choir" });
  return {
    base, instance,
    // An admin takes Sam out. The space says so when next asked.
    remove: () => postJSON(`${base}/api/admin/users/${sam.userId}/remove`, { member: true }, adminHeaders(ADMIN)),
    // …and Sam comes back on a new invite, somewhere else, to a chat of the same name.
    async back() {
      sam = await join("Sam", ada);
      const chat = await createThread(base, "Basses", ada, [ada, sam]);
      await postMessage(base, chat, ada, "Welcome back", Date.now());
    },
    // Everyone's connection drops, and from then on: the space answers (up),
    // nothing does (down), or its hosting says 403 by itself (blocked).
    up: () => answer(undefined),
    down: () => answer(""),
    blocked: () => answer("HTTP/1.1 403 Forbidden\r\nContent-Type: text/html\r\nContent-Length: 14\r\nConnection: close\r\n\r\n<h1>Sorry</h1>"),
    close() { door.close(); answer(""); proc.kill("SIGKILL"); rmSync(dir, { recursive: true, force: true }); },
  };
}
