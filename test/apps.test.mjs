// Tests for the mini-app framework + the /todo app.  node test/apps.test.mjs
import assert from "node:assert/strict";
import {
  parseCommand,
  runCommand,
  isAppType,
  foldEvent,
  appStateFor,
  resetThread,
  setEmitTransport,
} from "../web/static/apps.js";
import { reduce } from "../web/static/apps/todo.js"; // registers the /todo app

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.message));
    failures++;
  }
}

// ---- command parsing ----------------------------------------------------

await test("parseCommand splits a registered command and its args", () => {
  assert.deepEqual(parseCommand("/todo buy milk"), { name: "/todo", args: "buy milk" });
});

await test("parseCommand trims surrounding arg whitespace", () => {
  assert.deepEqual(parseCommand("/todo   buy milk  "), { name: "/todo", args: "buy milk" });
});

await test("parseCommand allows a bare command with no args", () => {
  assert.deepEqual(parseCommand("/todo"), { name: "/todo", args: "" });
});

await test("parseCommand ignores plain text and unknown commands", () => {
  assert.equal(parseCommand("hello"), null);
  assert.equal(parseCommand("/nope do a thing"), null); // no app owns /nope → sends as chat
  assert.equal(parseCommand(""), null);
});

// ---- command execution → emitted event ----------------------------------

await test("runCommand emits a todo.add event with a fresh id", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => {
    sent.push({ threadId, event });
    return Promise.resolve(true);
  });
  assert.equal(runCommand("/todo buy milk", "t1"), true);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].threadId, "t1");
  assert.equal(sent[0].event.type, "todo.add");
  assert.equal(sent[0].event.text, "buy milk");
  assert.ok(sent[0].event.id, "add carries a generated id");
});

await test("runCommand returns false (and emits nothing) for non-commands", () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push(event), Promise.resolve(true)));
  assert.equal(runCommand("just a message", "t1"), false);
  assert.equal(sent.length, 0);
});

await test("an empty /todo emits nothing", () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push(event), Promise.resolve(true)));
  assert.equal(runCommand("/todo   ", "t1"), true); // handled (consumed), but no event
  assert.equal(sent.length, 0);
});

// ---- type ownership -----------------------------------------------------

await test("isAppType recognises todo events, not chat", () => {
  assert.equal(isAppType("todo.add"), true);
  assert.equal(isAppType("todo.done"), true);
  assert.equal(isAppType("chat"), false);
  assert.equal(isAppType(null), false);
  assert.equal(isAppType(undefined), false);
});

// ---- the reducer (pure) -------------------------------------------------

await test("reduce adds, completes, reopens, and removes items", () => {
  let s = reduce(undefined, { type: "todo.add", id: "a", text: "apples", name: "Jo" });
  assert.deepEqual(s.items, [{ id: "a", text: "apples", done: false, by: "Jo" }]);

  s = reduce(s, { type: "todo.add", id: "b", text: "bread" });
  assert.equal(s.items.length, 2);

  s = reduce(s, { type: "todo.done", id: "a" });
  assert.equal(s.items.find((i) => i.id === "a").done, true);

  s = reduce(s, { type: "todo.reopen", id: "a" });
  assert.equal(s.items.find((i) => i.id === "a").done, false);

  s = reduce(s, { type: "todo.remove", id: "a" });
  assert.deepEqual(s.items.map((i) => i.id), ["b"]);
});

await test("reduce ignores a malformed add (missing text) and unknown events", () => {
  let s = reduce(undefined, { type: "todo.add", id: "a" }); // no text
  assert.deepEqual(s.items, []);
  s = reduce(s, { type: "todo.done", id: "ghost" }); // unknown id — no-op
  assert.deepEqual(s.items, []);
  s = reduce(s, { type: "something.else" }); // not ours
  assert.deepEqual(s.items, []);
});

await test("reduce does not mutate the previous state (snapshot-safe)", () => {
  const s0 = reduce(undefined, { type: "todo.add", id: "a", text: "apples" });
  const s1 = reduce(s0, { type: "todo.done", id: "a" });
  assert.equal(s0.items[0].done, false, "prior state untouched");
  assert.equal(s1.items[0].done, true);
  assert.notEqual(s0, s1);
});

// ---- folding a stream into per-thread state -----------------------------

await test("foldEvent accumulates a thread's app state and isolates threads", () => {
  resetThread("t1");
  resetThread("t2");
  const app = foldEvent("t1", { type: "todo.add", id: "a", text: "apples" }, {});
  assert.equal(app.name, "todo");
  foldEvent("t1", { type: "todo.add", id: "b", text: "bread" }, {});
  foldEvent("t2", { type: "todo.add", id: "c", text: "cheese" }, {});
  foldEvent("t1", { type: "todo.done", id: "a" }, {});

  const s1 = appStateFor("t1", "todo");
  assert.deepEqual(s1.items.map((i) => i.id), ["a", "b"]);
  assert.equal(s1.items.find((i) => i.id === "a").done, true);
  assert.deepEqual(appStateFor("t2", "todo").items.map((i) => i.id), ["c"]);
});

await test("foldEvent returns null for a type no app owns", () => {
  assert.equal(foldEvent("t1", { type: "chat", text: "hi" }, {}), null);
});

await test("resetThread clears a thread's folded state", () => {
  foldEvent("t3", { type: "todo.add", id: "x", text: "x" }, {});
  assert.ok(appStateFor("t3", "todo"));
  resetThread("t3");
  assert.equal(appStateFor("t3", "todo"), undefined);
});

await test("foldEvent is idempotent per server message id (no dup on re-fold)", () => {
  resetThread("t4");
  // The same message (msg id 42) folded twice — as happens when catch-up re-reads
  // the window on every thread re-open — must add the item only once.
  const first = foldEvent("t4", { type: "todo.add", id: "a", text: "apples" }, { id: 42 });
  const again = foldEvent("t4", { type: "todo.add", id: "a", text: "apples" }, { id: 42 });
  assert.equal(first.name, "todo"); // first fold applied, returns the app
  assert.equal(again, null); // duplicate message → skipped, returns null (no line)
  assert.deepEqual(appStateFor("t4", "todo").items.map((i) => i.id), ["a"]);
  // A genuinely different message still folds.
  foldEvent("t4", { type: "todo.add", id: "b", text: "bread" }, { id: 43 });
  assert.deepEqual(appStateFor("t4", "todo").items.map((i) => i.id), ["a", "b"]);
  // After reset, the same message id may fold again (fresh window rebuild).
  resetThread("t4");
  const afterReset = foldEvent("t4", { type: "todo.add", id: "a", text: "apples" }, { id: 42 });
  assert.equal(afterReset.name, "todo");
  assert.deepEqual(appStateFor("t4", "todo").items.map((i) => i.id), ["a"]);
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
