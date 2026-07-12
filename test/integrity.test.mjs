// 🤖 integrity.test.mjs — the client half of the tamper-evidence wire format.
// The chain-hash vector here is the SAME frozen value checkpoint_test.go pins
// (TestCheckpointHashVectors): if either side drifts, web and server disagree
// about what a valid chain looks like — fix the code, not the vector.
import assert from "node:assert/strict";
import { generateKeyPairSync, sign as edSign } from "node:crypto";
import {
  chainHashHex, ed25519Verifier, verifyCheckpointPage, gossipVerdict, createIntegrity, AHEAD_GRACE_MS,
} from "../web/static/integrity.js";

const results = [];
async function test(name, fn) {
  try {
    await fn();
    results.push(`PASS  ${name}`);
  } catch (e) {
    results.push(`FAIL  ${name}: ${e.message}`);
    process.exitCode = 1;
  }
}

// ---- test key + checkpoint builder ---------------------------------------

const { publicKey, privateKey } = generateKeyPairSync("ed25519");
// Raw 32-byte public key = SPKI DER minus its fixed 12-byte prefix.
const pubB64 = publicKey.export({ format: "der", type: "spki" }).subarray(12).toString("base64");

async function mkCheckpoint({ id, seqFrom, seqTo, prevChain, pub = pubB64, tamper = {} }) {
  const root = String(seqTo).repeat(4).padEnd(64, "a"); // roots aren't checked client-side yet
  const chain = await chainHashHex(prevChain, root, seqTo);
  const payload = { seq_from: seqFrom, seq_to: seqTo, root, prev_chain: prevChain, chain, ts: 1700000000, pub, ...tamper.payload };
  const payloadB64 = Buffer.from(JSON.stringify(payload)).toString("base64");
  const sig = tamper.sig || edSign(null, Buffer.from(payloadB64, "utf8"), privateKey).toString("base64");
  return {
    id, seq_from: payload.seq_from, seq_to: tamper.rowSeqTo ?? payload.seq_to,
    root, chain: tamper.rowChain ?? payload.chain, ts: payload.ts,
    signed: JSON.stringify({ payload: payloadB64, sig }),
    _chain: chain,
  };
}

// ---- pure core ------------------------------------------------------------

await test("chain hash matches the Go frozen vector", async () => {
  const got = await chainHashHex("", "7a94be3e3002c1afe379246c90db6fd04fdf438b0dc78da06ca6c3f130a5cec0", 2);
  assert.equal(got, "b95fd584ded27920b2b8aa67add5b59269ac572f2924d1fb5a1387e650b5344e");
});

await test("verifies a well-formed two-link page", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  const c2 = await mkCheckpoint({ id: 2, seqFrom: 4, seqTo: 9, prevChain: c1._chain });
  const verify = await ed25519Verifier(pubB64);
  assert.ok(verify, "node WebCrypto should support Ed25519");
  const out = await verifyCheckpointPage({ checkpoints: [c1, c2], publicKey: pubB64, prior: null, verify });
  assert.equal(out.alerts.length, 0);
  assert.deepEqual(out.head, { id: 2, seqTo: 9, chain: c2._chain });
  assert.deepEqual(out.hist.map((h) => h[0]), [3, 9]);
});

await test("a tampered signature stops the walk", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "", tamper: { sig: Buffer.alloc(64).toString("base64") } });
  const verify = await ed25519Verifier(pubB64);
  const out = await verifyCheckpointPage({ checkpoints: [c1], publicKey: pubB64, prior: null, verify });
  assert.equal(out.alerts[0].kind, "bad-signature");
  assert.equal(out.head, null);
});

await test("a broken link stops the walk", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  const c2 = await mkCheckpoint({ id: 2, seqFrom: 4, seqTo: 9, prevChain: "f".repeat(64) });
  const out = await verifyCheckpointPage({ checkpoints: [c1, c2], publicKey: pubB64, prior: null, verify: null });
  assert.equal(out.alerts[0].kind, "broken-link");
  assert.equal(out.head.seqTo, 3); // c1 stands, c2 rejected
});

await test("a payload naming a different key stops the walk", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "", pub: "someoneElse" });
  const out = await verifyCheckpointPage({ checkpoints: [c1], publicKey: pubB64, prior: null, verify: null });
  assert.equal(out.alerts[0].kind, "key-change");
});

await test("row columns drifting from the payload stop the walk", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "", tamper: { rowChain: "0".repeat(64) } });
  const out = await verifyCheckpointPage({ checkpoints: [c1], publicKey: pubB64, prior: null, verify: null });
  assert.equal(out.alerts[0].kind, "row-drift");
});

await test("gossip verdicts", async () => {
  const head = { id: 2, seqTo: 9, chain: "c9" };
  const hist = [[3, "c3"], [9, "c9"]];
  assert.equal(gossipVerdict(head, hist, [9, "c9"]), "match");
  assert.equal(gossipVerdict(head, hist, [9, "XX"]), "fork");
  assert.equal(gossipVerdict(head, hist, [12, "cX"]), "ahead");
  assert.equal(gossipVerdict(head, hist, [3, "c3"]), "match");
  assert.equal(gossipVerdict(head, hist, [3, "XX"]), "fork");
  assert.equal(gossipVerdict(head, hist, [2, "c2"]), "unknown-old");
  assert.equal(gossipVerdict(null, [], [9, "c9"]), "no-head");
  assert.equal(gossipVerdict(head, hist, "junk"), "none");
});

// ---- stateful monitor ------------------------------------------------------

function fakeStore() {
  const m = new Map();
  return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v) };
}

await test("poll advances the head and gossips it out", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  const mon = createIntegrity({
    store: fakeStore(),
    fetchPage: async () => ({ checkpoints: [c1], public_key: pubB64 }),
  });
  await mon.poll();
  assert.deepEqual(mon.gossipOut(), [3, c1._chain]);
  assert.equal(mon.state().alerts.length, 0);
  assert.equal(mon.state().sigOk, true);
});

await test("a vanished head is a rollback alert", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  let serve = [c1];
  const mon = createIntegrity({
    store: fakeStore(),
    fetchPage: async () => ({ checkpoints: serve, public_key: pubB64 }),
  });
  await mon.poll();
  serve = []; // the server "forgot" the chain
  await mon.poll();
  assert.equal(mon.state().alerts[0].kind, "rollback");
});

await test("ahead gossip resolves on catch-up, forks on mismatch, withholds on timeout", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  const c2 = await mkCheckpoint({ id: 2, seqFrom: 4, seqTo: 9, prevChain: c1._chain });
  let t = 0;
  let serve = [c1];
  const mon = createIntegrity({
    store: fakeStore(),
    fetchPage: async (after) => ({ checkpoints: serve.filter((c) => c.id > after), public_key: pubB64 }),
    now: () => t,
  });
  await mon.poll();
  // Peer verified c2's head before we saw it → pending, not an alert.
  assert.equal(mon.gossipIn([9, c2._chain]), "ahead");
  serve = [c1, c2];
  await mon.poll(); // catches up, pending resolves silently
  assert.equal(mon.state().alerts.length, 0);
  assert.equal(mon.state().pending, null);
  // A peer ahead with a head the server never shows us → withheld after grace.
  assert.equal(mon.gossipIn([20, "x".repeat(64)]), "ahead");
  t += AHEAD_GRACE_MS + 1;
  await mon.poll();
  assert.equal(mon.state().alerts.at(-1).kind, "withheld");
});

await test("fork gossip alerts immediately", async () => {
  const c1 = await mkCheckpoint({ id: 1, seqFrom: 1, seqTo: 3, prevChain: "" });
  const mon = createIntegrity({
    store: fakeStore(),
    fetchPage: async () => ({ checkpoints: [c1], public_key: pubB64 }),
  });
  await mon.poll();
  assert.equal(mon.gossipIn([3, "not-our-chain"]), "fork");
  assert.equal(mon.state().alerts[0].kind, "gossip-fork");
});

for (const r of results) console.log(r);
if (process.exitCode) console.log("\nSOME TESTS FAILED");
else console.log("\nALL PASSED");
