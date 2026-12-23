// 🤖 fake-home.mjs: a home server that is only ever locked, for looking at the
// apps' locked screens (./tools/dev test locked). It keeps nothing and signs
// nobody in: the token a test puts in the app says what it should see.
//
//   node tools/fake-home.mjs [port]     prints its address
//
// A token is "<account>.<answer>":
//   account  key | both | device | phrase | unread   what can open the list
//   answer   wait     nobody answers a request
//            codes    another device answers, and never taps Allow
//            allow    …and has already tapped it
//            no       …and says no
//            offline  every call is cut off
//            ended    home no longer knows this sign-in
import { createServer } from "node:http";
import { pathToFileURL } from "node:url";
import { newApprovalKeys, wrapForNewDevice } from "../home/web/static/approvals.js";
import { generateDEK, sealBlob } from "../home/web/static/crypto.js";
import { derivePhrase, wrapDEKForPhrase } from "../home/web/static/phrase.js";

export const PHRASE = "correct-horse-battery-staple-orbit-velvet-lantern";
const KEY_ID = "credAAAAAAAAAAAAAAAA", DEVICE = "device/" + "A".repeat(22);

export async function fakeHome(port = 0) {
  const dek = await generateDEK();
  const kek = (await derivePhrase(PHRASE)).kek;
  const wrap = { [KEY_ID]: "x", [DEVICE]: "x", "phrase/v1": await wrapDEKForPhrase(dek, kek) };
  const has = { key: [KEY_ID, "phrase/v1", DEVICE], both: ["phrase/v1", DEVICE], device: [DEVICE], phrase: ["phrase/v1"], unread: [DEVICE] };
  const requests = new Map();
  let asked = 0;

  const server = createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    const send = (status, out, headers = {}) => { res.writeHead(status, { "Content-Type": "application/json", ...headers }); res.end(Buffer.isBuffer(out) ? out : JSON.stringify(out ?? {})); };
    const [account, answer] = (req.headers.authorization || "").replace("Bearer ", "").split(".");
    const path = new URL(req.url, "http://x").pathname;
    if (path === "/api/features") return send(200, {});
    if (!has[account]) return send(404, {});
    if (answer === "offline") return req.socket.destroy();
    if (answer === "ended") return send(401, { error: "no such session" });
    if (path === "/api/blob" && req.method === "GET") {
      const keys = Object.fromEntries(has[account].map((k) => [k, wrap[k]]));
      return send(200, Buffer.from(await sealBlob({ v: 1, servers: [] }, dek, keys)), { ETag: '"1"' });
    }
    if (path === "/api/anchors") {
      if (account === "unread") return send(500, {});
      const rows = [{ kind: "siwa", id: "apple" }];
      if (has[account].includes("phrase/v1")) rows.push({ kind: "phrase", id: "phrase" });
      if (has[account].includes(KEY_ID)) rows.push({ kind: "passkey", id: KEY_ID });
      return send(200, { account: "K7Q2-9FMX", anchors: rows });
    }
    if (path === "/api/approvals" && req.method === "POST") {
      const id = "r" + ++asked;
      requests.set(id, { keys: await newApprovalKeys(), at: Date.now() });
      return send(200, { id });
    }
    const [, id, step] = path.match(/^\/api\/approvals\/([^/]+)(?:\/(\w+))?$/) || [];
    const r = requests.get(id);
    if (!r) return send(404, {});
    if (req.method === "DELETE") { requests.delete(id); return send(204); }
    if (step === "reveal") { r.pubN = JSON.parse(body).pub; return send(200, {}); }
    if (step === "claim") return send(200, { wrap: await wrapForNewDevice(dek, r.pubN, r.keys) });
    if (answer === "wait") return send(200, { state: "open" });
    if (answer === "no") return send(200, { state: "declined" });
    return send(200, { state: r.pubN && answer === "allow" ? "approved" : "contributed", pub_a: r.keys.pub, nonce_a: r.keys.nonce });
  });
  await new Promise((done) => server.listen(port, "localhost", done));
  return { url: `http://localhost:${server.address().port}`, close: () => server.close() };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  console.log((await fakeHome(Number(process.argv[2]) || 0)).url);
}
