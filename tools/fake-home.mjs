// 🤖 fake-home.mjs: a home server that is only ever locked, for looking at the
// apps' locked screens (./tools/dev test locked). It keeps nothing and signs
// nobody in: the token a test puts in the app says what it should see.
//
//   node tools/fake-home.mjs [port [lchat]]     prints its address
//
// A token is "<account>.<answer>":
//   account  key | both | device | phrase | unread   what can open the list
//            one | many    signed in, with a key to one space or to three in
//                          the list (SPACES). These keep what's saved to them.
//            away          …with Sam's key to the space below
//   answer   wait     nobody answers a request
//            codes    another device answers, and never taps Allow
//            allow    …and has already tapped it
//            no       …and says no
//            offline  every call is cut off
//            ended    home no longer knows this sign-in
//   "signs" is a phone that opens its list (KEY), with a saved key that only
//   signs in: "Fix this" in Ways to unlock. Its saves are kept, until /test/end.
//            nosave   the first save of that key's entry is cut off
//   "fresh" started fresh: the list has Book club, the phrase opens it, and the old
//   one, with The Commons, is held under the made-up saved key. Kept like "signs".
//
// The other half: a phone signed in as "both.wait" and holding KEY can let a
// device in, and a test plays that device:
//   POST /test/ask      asks. ?slow: its code waits for /test/answer.
//                       ?wrong: it isn't the device it said it was.
//   POST /test/answer   the slow one's code is ready
//   POST /test/end      every request runs out, and every list is as it started
//   POST /test/list     every list is as it started
//
// Given an lchat binary, there's a real space too, with Sam in it:
//   POST /test/space          a new one. Answers with Sam's key to it, as the
//                             apps keep it.
//   POST /test/space/<what>   remove | back | up | down | blocked (test-space.mjs)
import { createServer } from "node:http";
import { pathToFileURL } from "node:url";
import { commitFor, newApprovalKeys, openHandover, sealLabel, wrapForNewDevice } from "../home/web/static/approvals.js";
import { exportDEK, importDEK, kekFromPRF, sealBlob, unpackBlob, wrapDEK } from "../home/web/static/crypto.js";
import { derivePhrase, wrapDEKForPhrase } from "../home/web/static/phrase.js";
import { testSpace } from "./test-space.mjs";

export const PHRASE = "correct-horse-battery-staple-orbit-velvet-lantern";
export const KEY = "A".repeat(43); // 32 zero bytes: a made-up account's
export const SPACES = ["Choir", "Rowing", "Book club"];
const KEY_ID = "credAAAAAAAAAAAAAAAA", SIGNS_ONLY = "credBBBBBBBBBBBBBBBB", DEVICE = "device/" + "A".repeat(22);

export async function fakeHome(port = 0, lchat = "") {
  const dek = await importDEK(KEY);
  const kek = (await derivePhrase(PHRASE)).kek;
  // The passkey's key was made somewhere it answers differently: a made-up
  // passkey signing in here (LCHAT_TEST_PASSKEY) finds it doesn't open.
  const elsewhere = await wrapDEK(dek, await kekFromPRF(new Uint8Array(32).fill(7)));
  const wrap = { [KEY_ID]: elsewhere, [DEVICE]: "x", "phrase/v1": await wrapDEKForPhrase(dek, kek) };
  const has = { key: [KEY_ID, "phrase/v1", DEVICE], both: ["phrase/v1", DEVICE], device: [DEVICE], phrase: ["phrase/v1"], unread: [DEVICE], signs: [DEVICE], fresh: ["phrase/v1", DEVICE] };
  has.one = has.many = has.away = has.key;
  // What a space in the list looks like: a key that isn't the one on the device.
  const listed = (name) => ({ url: `https://${name.toLowerCase().replace(" ", "-")}.invalid`, name,
    credentials: { token: "list-token", userPub: "list-pub", userPriv: "list-priv", name: "Sam" } });
  const servers = SPACES.map(listed);
  const oldKey = await importDEK("B".repeat(43));
  const old = await sealBlob({ v: 1, servers: [listed("The Commons")] }, oldKey, { [KEY_ID]: await wrapDEK(oldKey, await kekFromPRF(new Uint8Array(32))) });
  // The lists that keep what's saved to them, as they start. One each, except
  // that every "signs" or "fresh" token has its own.
  const holds = {
    one: () => ({ v: 1, servers: servers.slice(0, 1) }),
    many: () => ({ v: 1, servers }),
    signs: () => ({ v: 1, servers: [], devices: { [DEVICE.slice(7)]: { label: "Eleven on iPad", added: Date.UTC(2026, 11, 1) } }, methods: { ["passkey/" + KEY_ID]: { label: "1Password" } } }),
    fresh: () => ({ v: 1, servers: [listed("Book club")], fresh: { at: Date.now() - 1000 } }),
  };
  const saved = new Map(); // -> { bytes, version, cut }
  let space;
  const samsList = () => {
    const { origin: url, groupName: name, deviceToken: token, userPub, userPriv, screenName } = space.instance();
    holds.away = () => ({ v: 1, servers: [{ url, name, credentials: { token, userPub, userPriv, name: screenName } }] });
    saved.delete("away");
  };
  const requests = new Map(), asks = new Map();
  let asked = 0;

  const server = createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks);
    const send = (status, out, headers = {}) => { res.writeHead(status, { "Content-Type": "application/json", ...headers }); res.end(Buffer.isBuffer(out) ? out : JSON.stringify(out ?? {})); };
    const [account, answer] = (req.headers.authorization || "").replace("Bearer ", "").split(".");
    const { pathname: path, searchParams: how } = new URL(req.url, "http://x");
    if (path === "/test/ask") {
      asks.set("n" + ++asked, { keys: await newApprovalKeys(), created: asked, slow: how.has("slow"), wrong: how.has("wrong") });
      return send(200, {});
    }
    if (path === "/test/answer") { for (const a of asks.values()) a.slow = false; return send(200, {}); }
    if (path === "/test/list") { saved.clear(); return send(200, {}); }
    if (path === "/test/space" && lchat) {
      space?.close();
      space = await testSpace(lchat);
      samsList();
      return send(200, space.instance());
    }
    if (path.startsWith("/test/space/") && space) {
      await space[path.slice("/test/space/".length)]();
      samsList();
      return send(200, {});
    }
    if (path === "/test/end") { asks.clear(); saved.clear(); return send(200, {}); }
    if (path === "/api/features") return send(200, {});
    if (!has[account]) return send(404, {});
    if (answer === "offline") return req.socket.destroy();
    if (answer === "ended") return send(401, { error: "no such session" });
    if (path === "/api/blob/held") return send(200, { held: account === "fresh" ? [{ blob: Buffer.from(old).toString("base64url") }] : [] });
    if (path === "/api/blob" && holds[account]) {
      const which = account === "signs" || account === "fresh" ? account + "." + answer : account;
      if (!saved.has(which)) {
        const keys = Object.fromEntries(has[account].map((k) => [k, wrap[k]]));
        saved.set(which, { version: 1, bytes: Buffer.from(await sealBlob(holds[account](), dek, keys)), cut: answer === "nosave" });
      }
      const at = saved.get(which);
      if (req.method === "GET") return send(200, at.bytes, { ETag: `"${at.version}"` });
      if (req.headers["if-match"] !== `"${at.version}"`) return send(409, {});
      if (at.cut && unpackBlob(body).keys[KEY_ID]) { at.cut = false; return req.socket.destroy(); }
      Object.assign(at, { bytes: body, version: at.version + 1 });
      return send(200, { version: String(at.version) });
    }
    if (path === "/api/blob" && req.method === "GET") {
      const keys = Object.fromEntries(has[account].map((k) => [k, wrap[k]]));
      return send(200, Buffer.from(await sealBlob({ v: 1, servers: [] }, dek, keys)), { ETag: '"1"' });
    }
    if (path === "/api/anchors") {
      if (account === "unread") return send(500, {});
      const rows = [{ kind: "siwa", id: "apple" }];
      if (has[account].includes("phrase/v1")) rows.push({ kind: "phrase", id: "phrase" });
      if (has[account].includes(KEY_ID) || account === "signs" || account === "fresh") rows.push({ kind: "passkey", id: KEY_ID });
      if (account === "both") rows.push({ kind: "passkey", id: SIGNS_ONLY });
      return send(200, { account: "K7Q2-9FMX", anchors: rows });
    }
    if (path === "/api/approvals" && req.method === "POST") {
      const id = "r" + ++asked;
      requests.set(id, { keys: await newApprovalKeys(), at: Date.now() });
      return send(200, { id });
    }
    if (path === "/api/approvals") {
      const approvals = await Promise.all([...asks].filter(([, a]) => !a.pubA).map(async ([id, a]) => ({
        id, state: "waiting", created: a.created,
        commit: await commitFor(a.keys.pub, a.wrong ? a.keys.pub : a.keys.nonce),
      })));
      return send(200, { approvals });
    }
    const [, id, step] = path.match(/^\/api\/approvals\/([^/]+)(?:\/(\w+))?$/) || [];
    const a = asks.get(id);
    if (a) {
      if (req.method === "DELETE") { asks.delete(id); return send(204); }
      if (step === "contribute") { a.pubA = JSON.parse(body).pub; return send(200, {}); }
      if (step === "approve") { // only the real key, wrapped for this device, will do
        const got = await openHandover(JSON.parse(body).wrap, a.keys.priv, a.pubA).then(exportDEK).catch(() => "");
        return send(got === KEY ? 200 : 400, {});
      }
      if (a.slow) return send(200, { state: "contributed" });
      return send(200, { state: "revealed", label: await sealLabel("Eleven on iPad", a.pubA), pub_n: a.keys.pub, nonce_n: a.keys.nonce });
    }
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
  return { url: `http://localhost:${server.address().port}`, close: () => { server.close(); space?.close(); } };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const home = await fakeHome(Number(process.argv[2]) || 0, process.argv[3]);
  process.on("SIGTERM", () => { home.close(); process.exit(); });
  console.log(home.url);
}
