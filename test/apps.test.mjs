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
  setScheduleTransport,
  setAppThreadResolver,
  setCurrentUser,
  setToast,
  messageActionsFor,
  notifyLive,
  seedThread,
  takeSnapshot,
  addItem,
  updateItem,
  removeItem,
} from "../web/static/apps.js";
import { app as todoApp } from "../web/static/apps/todo.js"; // registers the /todo app
import { app as pollApp } from "../web/static/apps/poll.js";
import { app as remindApp, parseReminder } from "../web/static/apps/remind.js";
import { app as bookmarksApp } from "../web/static/apps/bookmarks.js"; // registers "Save link"

// Each app's fold is synthesised from its `events` map by defineApp — the same
// (state, event) → state reducer the framework folds with. Test it directly.
const reduce = todoApp.reduce;
const pollReduce = pollApp.reduce;
const remindReduce = remindApp.reduce;
const bookmarksReduce = bookmarksApp.reduce;

// todo is a "personal" app: its command routes to the user's app-thread. In tests
// we stub the resolver so it lands in a known thread, and give ctx a user id.
setCurrentUser("u1");
setAppThreadResolver(async () => "todoThread");
const tick = () => new Promise((r) => setTimeout(r, 0)); // let runCommand's async emit flush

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

await test("runCommand routes a personal /todo into the app-thread and emits", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => {
    sent.push({ threadId, event });
    return Promise.resolve(true);
  });
  // typed from some chat "chatX" — it must land in the resolved app-thread, not chatX
  assert.equal(runCommand("/todo buy milk", "chatX"), true);
  await tick();
  assert.equal(sent.length, 1);
  assert.equal(sent[0].threadId, "todoThread"); // routed to the app-thread, not "chatX"
  assert.equal(sent[0].event.type, "todo.add");
  assert.equal(sent[0].event.text, "buy milk");
  assert.ok(sent[0].event.id, "add carries a generated id");
});

await test("runCommand returns false (and emits nothing) for non-commands", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push(event), Promise.resolve(true)));
  assert.equal(runCommand("just a message", "chatX"), false);
  await tick();
  assert.equal(sent.length, 0);
});

await test("an empty /todo emits nothing", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push(event), Promise.resolve(true)));
  assert.equal(runCommand("/todo   ", "chatX"), true); // handled (consumed), but no event
  await tick();
  assert.equal(sent.length, 0);
});

// ---- type ownership (derived from each app's events map) ----------------

await test("isAppType recognises todo events, not chat", () => {
  assert.equal(isAppType("todo.add"), true);
  assert.equal(isAppType("todo.done"), true);
  assert.equal(isAppType("chat"), false);
  assert.equal(isAppType(null), false);
  assert.equal(isAppType(undefined), false);
});

await test("an app's owned types are the keys of its events map", () => {
  // defineApp derives app.types from Object.keys(events) — one source of truth,
  // so a handled event can never be missing from the owned-type set.
  assert.deepEqual(todoApp.types, ["todo.add", "todo.done", "todo.reopen", "todo.remove"]);
  assert.deepEqual(pollApp.types, ["poll.create", "poll.vote"]);
});

// ---- collection helpers (the immutable list ops reducers build on) -------

await test("addItem appends, dedupes by id, and never mutates the input", () => {
  const a = [{ id: "1", v: 1 }];
  const b = addItem(a, { id: "2", v: 2 });
  assert.deepEqual(b.map((i) => i.id), ["1", "2"]);
  assert.equal(a.length, 1, "input array untouched");
  const c = addItem(b, { id: "2", v: 99 }); // duplicate id → no-op add
  assert.deepEqual(c.map((i) => i.id), ["1", "2"]);
  assert.equal(c.find((i) => i.id === "2").v, 2, "existing item wins, not overwritten");
  assert.notEqual(c, b, "still returns a fresh array (safe to sort in place)");
});

await test("updateItem patches one item into a fresh array; removeItem drops it", () => {
  const a = [{ id: "1", done: false }, { id: "2", done: false }];
  const b = updateItem(a, "2", { done: true });
  assert.equal(b.find((i) => i.id === "2").done, true);
  assert.equal(a.find((i) => i.id === "2").done, false, "input untouched");
  assert.notEqual(b, a);
  const c = removeItem(b, "1");
  assert.deepEqual(c.map((i) => i.id), ["2"]);
  assert.equal(b.length, 2, "input untouched");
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

// ---- the other apps' reducers (pure) ------------------------------------

await test("poll: create then votes tally, last-writer-wins per user", () => {
  let s = pollReduce(undefined, { type: "poll.create", id: "p1", q: "Lunch?", options: ["Pizza", "Sushi"] });
  assert.equal(s.polls.length, 1);
  s = pollReduce(s, { type: "poll.create", id: "p1", q: "Lunch?", options: ["Pizza", "Sushi"] }); // dup id
  assert.equal(s.polls.length, 1, "poll.create is deduped by id");
  s = pollReduce(s, { type: "poll.vote", pollId: "p1", choice: 0, uid: "a" });
  s = pollReduce(s, { type: "poll.vote", pollId: "p1", choice: 1, uid: "b" });
  s = pollReduce(s, { type: "poll.vote", pollId: "p1", choice: 1, uid: "a" }); // a changes vote
  const votes = s.polls[0].votes;
  assert.equal(votes["a"], 1, "last vote wins");
  assert.equal(votes["b"], 1);
  s = pollReduce(s, { type: "poll.vote", pollId: "ghost", choice: 0, uid: "a" }); // unknown poll
  assert.equal(Object.keys(s.polls[0].votes).length, 2);
});

await test("remind: parseReminder handles relative, clock, and explicit times", () => {
  // Relative: text before "in <n><unit>", when = now + offset.
  assert.deepEqual(parseReminder("Call mom in 2h", 0), { text: "Call mom", when: 2 * 3600000 });
  assert.deepEqual(parseReminder("stretch in 45m", 1000), { text: "stretch", when: 1000 + 45 * 60000 });
  // Clock time: next occurrence of 9:00, always in the future, within a day.
  const at = parseReminder("Standup at 9:00", 0);
  assert.equal(at.text, "Standup");
  assert.ok(at.when > 0 && at.when <= 24 * 3600000, "next 9:00 is within a day");
  // Explicit date after "|" (local midnight → 09:00 default), text preserved.
  const abs = parseReminder("Renew passport | 2026-08-01", 0);
  assert.equal(abs.text, "Renew passport");
  const d = new Date(abs.when);
  assert.equal(d.getFullYear(), 2026);
  assert.equal(d.getMonth(), 7); // August (0-based)
  assert.equal(d.getDate(), 1);
});

await test("remind: parseReminder rejects text with no time or a bad unit", () => {
  assert.equal(parseReminder("just a note", 0), null);
  assert.equal(parseReminder("", 0), null);
  assert.equal(parseReminder("do it in 3x", 0), null); // unknown unit
  assert.equal(parseReminder("in 2h", 0), null); // no text before the time
});

await test("remind: reduce adds (soonest first), fires, and dismisses", () => {
  let s = remindReduce(undefined, { type: "remind.add", id: "r1", text: "later", when: 300, ts: 1 });
  s = remindReduce(s, { type: "remind.add", id: "r1", text: "later", when: 300, ts: 1 }); // dup id
  assert.equal(s.items.length, 1);
  s = remindReduce(s, { type: "remind.add", id: "r2", text: "sooner", when: 100, ts: 2 });
  assert.equal(s.items[0].id, "r2", "sorted soonest-first");
  s = remindReduce(s, { type: "remind.fire", id: "r2" });
  assert.equal(s.items.find((i) => i.id === "r2").fired, true);
  s = remindReduce(s, { type: "remind.done", id: "r2" });
  assert.deepEqual(s.items.map((i) => i.id), ["r1"]);
});

await test("bookmarks: adds dedupe by id, newest first, carry `from`, removable", () => {
  let s = bookmarksReduce(undefined, { type: "bookmark.add", id: "b1", url: "https://a.com", note: "", ts: 1 });
  s = bookmarksReduce(s, { type: "bookmark.add", id: "b1", url: "https://a.com", note: "", ts: 1 }); // dup
  assert.equal(s.items.length, 1);
  s = bookmarksReduce(s, { type: "bookmark.add", id: "b2", url: "https://b.com", from: "Bob", ts: 2 });
  assert.equal(s.items[0].id, "b2", "newest first");
  assert.equal(s.items[0].from, "Bob", "keeps who shared it");
  s = bookmarksReduce(s, { type: "bookmark.remove", id: "b1" });
  assert.deepEqual(s.items.map((i) => i.id), ["b2"]);
});

// ---- snapshots: state that outlives the message window -------------------

await test("seedThread + foldEvent: snapshot state, skip covered ids, fold newer", () => {
  resetThread("s1");
  // Seed a snapshot covering message ids <= 100 with one existing item.
  seedThread("s1", { todo: { items: [{ id: "old", text: "from snapshot", done: false, by: "" }] } }, 100);
  assert.deepEqual(appStateFor("s1", "todo").items.map((i) => i.id), ["old"]);
  // An event AT or BELOW the horizon is recognised (returns the app — its inline
  // line may render) but not re-reduced: the snapshot already contains it.
  const covered = foldEvent("s1", { type: "todo.add", id: "old", text: "from snapshot" }, { id: 100 });
  assert.equal(covered && covered.name, "todo");
  assert.equal(appStateFor("s1", "todo").items.length, 1, "covered event not re-folded");
  // An event past the horizon folds normally on top of the seeded state.
  foldEvent("s1", { type: "todo.add", id: "new", text: "after snapshot" }, { id: 101 });
  assert.deepEqual(appStateFor("s1", "todo").items.map((i) => i.id), ["old", "new"]);
});

await test("seedThread is a no-op once the thread has live state", () => {
  resetThread("s2");
  foldEvent("s2", { type: "todo.add", id: "a", text: "live" }, { id: 5 });
  seedThread("s2", { todo: { items: [] } }, 99); // must not clobber the live fold
  assert.deepEqual(appStateFor("s2", "todo").items.map((i) => i.id), ["a"]);
});

await test("takeSnapshot returns new state once, anchored at the highest folded id", () => {
  resetThread("s3");
  assert.equal(takeSnapshot("s3"), null, "nothing folded → nothing to save");
  foldEvent("s3", { type: "todo.add", id: "a", text: "apples" }, { id: 7 });
  foldEvent("s3", { type: "todo.add", id: "b", text: "bread" }, { id: 9 });
  const snap = takeSnapshot("s3");
  assert.equal(snap.upTo, 9);
  assert.deepEqual(snap.states.todo.items.map((i) => i.id), ["a", "b"]);
  assert.equal(takeSnapshot("s3"), null, "clean after taking — no re-save loop");
  foldEvent("s3", { type: "todo.done", id: "a" }, { id: 10 });
  const snap2 = takeSnapshot("s3");
  assert.equal(snap2.upTo, 10, "re-dirtied by the next fold");
});

// ---- scheduling: ctx.schedule / ctx.unschedule ----------------------------

await test("/remind schedules a server-delivered fire, then records the sid", async () => {
  const sent = [];
  const scheduled = [];
  setEmitTransport((threadId, event) => (sent.push({ threadId, event }), Promise.resolve(true)));
  setScheduleTransport({
    schedule: async (threadId, event, whenMs) => {
      scheduled.push({ threadId, event, whenMs });
      return "sid-1";
    },
    cancel: async () => true,
  });
  assert.equal(runCommand("/remind Call mom in 2h", "chatX"), true);
  await tick();
  // The future remind.fire went to the scheduler, carrying its own notice
  // (what the service worker shows when the app is closed).
  assert.equal(scheduled.length, 1);
  assert.equal(scheduled[0].threadId, "todoThread"); // the resolved app-thread
  assert.equal(scheduled[0].event.type, "remind.fire");
  assert.equal(scheduled[0].event.notice.title, "⏰ Reminder");
  assert.equal(scheduled[0].event.notice.body, "Call mom");
  // The recorded reminder carries the schedule id, so ANY device can cancel it.
  assert.equal(sent.length, 1);
  assert.equal(sent[0].event.type, "remind.add");
  assert.equal(sent[0].event.sid, "sid-1");
  assert.equal(sent[0].event.id, scheduled[0].event.id, "fire targets the same reminder id");
});

await test("a failed schedule still records the reminder, sid-less (client fallback)", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push(event), Promise.resolve(true)));
  setScheduleTransport({ schedule: async () => null, cancel: async () => false });
  runCommand("/remind stretch in 5m", "chatX");
  await tick();
  assert.equal(sent.length, 1);
  assert.equal(sent[0].sid, "", "no sid — the render ticker owns firing");
});

// ---- spontaneous app → user communication ---------------------------------

await test("notifyLive toasts an event's own notice (no hook needed)", () => {
  const toasts = [];
  setToast((m) => toasts.push(m));
  resetThread("n1");
  notifyLive("n1", { type: "remind.fire", id: "r1", notice: { title: "⏰ Reminder", body: "Call mom" } });
  assert.deepEqual(toasts, ["⏰ Reminder — Call mom"]);
  // An event with no notice (and remind has no notify hook) stays silent.
  notifyLive("n1", { type: "remind.fire", id: "r2" });
  assert.equal(toasts.length, 1);
  // A type no app owns stays silent too.
  notifyLive("n1", { type: "mystery.event", notice: { title: "spoof" } });
  assert.equal(toasts.length, 1);
});

// ---- app-contributed message actions ------------------------------------

await test("messageActionsFor offers Save link only on messages with a link", () => {
  assert.deepEqual(messageActionsFor({ text: "no links here", from: "Bob" }), []);
  const acts = messageActionsFor({ text: "look at https://x.com now", from: "Bob" });
  assert.equal(acts.length, 1);
  assert.equal(acts[0].label, "Save link");
});

await test("Save link routes into the bookmarks app-thread with attribution", async () => {
  const sent = [];
  setEmitTransport((threadId, event) => (sent.push({ threadId, event }), Promise.resolve(true)));
  const acts = messageActionsFor({ text: "read https://x.com/post today", from: "Bob" });
  await acts[0].run(); // resolves the app-thread (stubbed → "todoThread") and emits
  assert.equal(sent.length, 1);
  assert.equal(sent[0].event.type, "bookmark.add");
  assert.equal(sent[0].event.url, "https://x.com/post");
  assert.equal(sent[0].event.from, "Bob", "records who posted the link");
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
