// 🤖 A warning goes once, whatever fails after it.
//   node --test test/warnonce.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { createWarnOnce } from "../web/static/warnonce.js";

const tab = () => { const m = new Map(); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v) }; };
// rig: a chat and a log of what was written down. how says what happens next.
function rig(storage = tab()) {
  const chat = [], log = [], how = { send: "sent", there: true, record: true };
  let n = 0;
  const make = () => createWarnOnce({
    storage,
    seal: async (uid, words) => ({ thread: "dm-" + uid, blob: `sealed ${++n}: ${words.length}` }),
    send: async (note) => { if (how.send !== "refused" && how.send !== "lost") chat.push(note.blob); return how.send === "lost" ? "unknown" : how.send; },
    there: async (note) => (how.there ? chat.includes(note.blob) : null),
    record: async (uid) => { if (how.record) log.push(uid); return how.record; },
  });
  return { chat, log, how, make };
}

test("sent once and written down once, however often it's pressed", async () => {
  const { chat, log, make } = rig(), w = make();
  assert.equal(await w.warn("ben", "Stop.", "r1"), true);
  assert.equal(await w.warn("ben", "Stop.", "r1"), true, "closing the report failed, say");
  assert.deepEqual([chat.length, log.length], [1, 1]);
  assert.equal(await w.warn("ben", "Stop.", "r2"), true);
  assert.equal(chat.length, 2, "another report is another warning");
});

test("sent, but not written down", async () => {
  const storage = tab(), { chat, log, how, make } = rig(storage), w = make();
  how.record = false;
  assert.equal(await w.warn("ben", "Stop.", "r"), false);
  assert.equal(w.sent("r"), true);
  assert.equal(await w.warn("ben", "Other words.", "r"), false);
  how.record = true;
  assert.equal(await make().warn("ben", "Other words.", "r"), true, "and after a reload");
  assert.deepEqual([chat.length, log.length], [1, 1]);
  assert.ok(!storage.getItem("lchat_warned").includes("Stop"));
});

test("closed another way after it went", async () => {
  const { chat, log, how, make } = rig(), w = make();
  await w.finish("r"); // nothing went
  how.record = false;
  await w.warn("ben", "Stop.", "r");
  await w.finish("r");
  how.record = true;
  await w.finish("r");
  await w.finish("r");
  assert.deepEqual([chat.length, log], [1, ["ben"]]);
});

test("not sent: the next press sends it", async () => {
  const { chat, log, how, make } = rig(), w = make();
  how.send = "refused";
  assert.equal(await w.warn("ben", "Stop.", "r"), false);
  assert.equal(w.sent("r"), false);
  how.send = "sent";
  assert.equal(await w.warn("ben", "Stop.", "r"), true);
  assert.deepEqual([chat.length, log.length], [1, 1]);
});

test("no answer: the chat says whether it went", async () => {
  for (const send of ["unknown", "lost"]) {
    const { chat, how, make } = rig(), w = make();
    how.send = send;
    assert.equal(await w.warn("ben", "Stop.", "r"), false);
    how.send = "sent";
    how.there = false;
    assert.equal(await w.warn("ben", "Stop.", "r"), false, "it can't be told yet, so nothing's sent");
    how.there = true;
    assert.equal(await w.warn("ben", "Stop.", "r"), true);
    assert.equal(chat.length, 1, send);
  }
});

test("asked twice at once", async () => {
  const { chat, make } = rig(), w = make();
  assert.deepEqual(await Promise.all([w.warn("ben", "Stop.", "r"), w.warn("ben", "Stop.", "r")]), [true, true]);
  assert.equal(chat.length, 1);
});

test("a tab that can't store anything", async () => {
  const no = () => { throw new Error("no storage"); };
  const { chat, how, make } = rig({ getItem: no, setItem: no }), w = make();
  how.record = false;
  await w.warn("ben", "Stop.", "r");
  how.record = true;
  assert.equal(await w.warn("ben", "Stop.", "r"), true);
  assert.equal(chat.length, 1);
  w.closed("r");
  assert.equal(w.sent("r"), false);
});
