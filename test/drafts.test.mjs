// 🤖 Tests for composer drafts (web/static/drafts.js): the seal/open round trip
// the local store relies on, and the "is it worth keeping" rule. The IndexedDB
// plumbing can't run in Node; the sealing and shape validation can.
//   node test/drafts.test.mjs
import assert from "node:assert/strict";
import { generateKey, encrypt } from "../web/static/crypto.js";
import { draftIsEmpty, sealDraft, openDraft } from "../web/static/drafts.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log(`PASS  ${name}`);
  } catch (e) {
    console.error(`FAIL  ${name}`);
    console.error(e);
    failures++;
  }
}

const IMG = { id: "b1", name: "p.jpg", type: "image/jpeg", w: 800, h: 600, bh: "LEHV6nWB2yk8" };
const VID = { id: "b2", name: "c.mp4", type: "video/mp4", size: 1234, w: 640, h: 360, dur: 3.5, poster: "b3" };
const FILE = { id: "b4", name: "d.pdf", type: "application/pdf", size: 99 };

await test("draftIsEmpty: nothing, whitespace and bad shapes are empty", () => {
  assert.equal(draftIsEmpty(null), true);
  assert.equal(draftIsEmpty(undefined), true);
  assert.equal(draftIsEmpty({}), true);
  assert.equal(draftIsEmpty({ md: "", atts: [] }), true);
  assert.equal(draftIsEmpty({ md: " \n\t ", atts: [] }), true);
  assert.equal(draftIsEmpty({ md: 5, atts: "x" }), true);
});

await test("draftIsEmpty: text or attachments make a draft", () => {
  assert.equal(draftIsEmpty({ md: "hi", atts: [] }), false);
  assert.equal(draftIsEmpty({ md: "", atts: [IMG] }), false);
  assert.equal(draftIsEmpty({ md: "  ", atts: [FILE] }), false);
  assert.equal(draftIsEmpty({ md: "hi" }), false);
});

await test("seal → open round-trips rich markdown and attachments", async () => {
  const { key } = await generateKey();
  const md = "**bold** _it_ `code`\n\n- one\n- two\n\n> quote 🌍 héllo";
  const blob = await sealDraft(key, { md, atts: [IMG, VID, FILE] });
  assert.equal(typeof blob, "string");
  assert.deepEqual(await openDraft(key, blob), { md, atts: [IMG, VID, FILE] });
});

await test("a draft of attachments only round-trips", async () => {
  const { key } = await generateKey();
  const blob = await sealDraft(key, { md: "", atts: [IMG] });
  assert.deepEqual(await openDraft(key, blob), { md: "", atts: [IMG] });
});

await test("the sealed blob holds no plaintext", async () => {
  const { key } = await generateKey();
  const blob = await sealDraft(key, { md: "attack at dawn", atts: [{ id: "b9", name: "secret-plan.pdf", type: "application/pdf", size: 1 }] });
  assert.ok(!blob.includes("attack"), "text leaked");
  assert.ok(!blob.includes("secret-plan"), "filename leaked");
});

await test("the wrong key opens to null", async () => {
  const { key } = await generateKey();
  const { key: other } = await generateKey();
  const blob = await sealDraft(key, { md: "hello", atts: [] });
  assert.equal(await openDraft(other, blob), null);
});

await test("garbage, empty and missing blobs open to null (never throw)", async () => {
  const { key } = await generateKey();
  assert.equal(await openDraft(key, "not-a-real-blob"), null);
  assert.equal(await openDraft(key, "AAAA"), null);
  assert.equal(await openDraft(key, ""), null);
  assert.equal(await openDraft(key, null), null);
  assert.equal(await openDraft(key, 42), null);
  assert.equal(await openDraft(null, "whatever"), null);
});

await test("malformed attachments are dropped, good ones kept", async () => {
  const { key } = await generateKey();
  const blob = await encrypt(key, {
    v: 1,
    md: "hi",
    atts: [IMG, null, 7, "x", [], { name: "no id" }, { id: 5 }, { id: "" }, FILE],
    ts: 1,
  });
  assert.deepEqual(await openDraft(key, blob), { md: "hi", atts: [IMG, FILE] });
});

await test("bad shapes and unknown versions open to null", async () => {
  const { key } = await generateKey();
  assert.equal(await openDraft(key, await encrypt(key, { v: 1, md: 5, atts: [] })), null);
  assert.equal(await openDraft(key, await encrypt(key, { v: 1, atts: [IMG] })), null);
  assert.equal(await openDraft(key, await encrypt(key, { v: 2, md: "hi", atts: [] })), null);
  assert.equal(await openDraft(key, await encrypt(key, [1, 2, 3])), null);
});

await test("a draft whose attachments were all malformed and text blank opens to null", async () => {
  const { key } = await generateKey();
  const blob = await encrypt(key, { v: 1, md: "  ", atts: [{ name: "no id" }], ts: 1 });
  assert.equal(await openDraft(key, blob), null);
});

await test("a non-array atts is treated as none", async () => {
  const { key } = await generateKey();
  const blob = await encrypt(key, { v: 1, md: "hi", atts: "nope", ts: 1 });
  assert.deepEqual(await openDraft(key, blob), { md: "hi", atts: [] });
});

if (failures) {
  console.error(`\n${failures} FAILED`);
  process.exit(1);
}
console.log("\nALL PASSED");
