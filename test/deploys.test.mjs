// Tests for the Deploys app — the reference webhook consumer.  node test/deploys.test.mjs
//
// Deploys folds an event type whose namespace it does NOT own
// ("webhooks.deploys", emitted by internal/hooks/hooks.go buildEvent), and its
// whole job is to judge an outside service's JSON. Both halves are worth
// pinning: a typo in the claimed type string makes the app silently inert
// (unclaimed types are ignored BY DESIGN — test/event-vectors/webhooks.json), and
// a careless payload read throws on input we do not control.
import assert from "node:assert/strict";
import { app } from "../web/static/apps/deploys.js";

let passed = 0;
function test(name, fn) {
  try {
    fn();
    console.log("PASS ", name);
    passed++;
  } catch (e) {
    console.error("FAIL ", name, "\n", e.message);
    process.exitCode = 1;
  }
}

// One delivery, shaped exactly as the sidecar builds it (buildEvent).
const delivery = (body, over = {}) => ({
  type: "webhooks.deploys",
  name: "CI runs",
  uid: "hookuser123",
  ts: 1752710400000,
  hook: { id: "wh-abc123", ns: "deploys" },
  req: { method: "POST", path: "/", query: {}, headers: {}, body, ...over },
});

const fold = (state, event, meta = { id: 1 }) => app.reduce(state, event, meta);

test("claims exactly the sidecar's type for ns=deploys", () => {
  // The coupling that makes or breaks the app: this string must equal
  // "webhooks." + the namespace an admin types into /webhooks.
  assert.deepEqual(app.types, ["webhooks.deploys"]);
});

test("lives only in a chat — a consumer folds only its own thread's log", () => {
  assert.deepEqual(app.places, ["chat"]);
});

test("declaring no space place keeps /help's @everyone clause off", () => {
  // apps.js: spacey = listedApps().some(a => a.places.includes("space")).
  // A listed app declaring "space" makes /help teach @everyone, which every
  // shipped commanded app then refuses — the dead end that gate exists to stop.
  assert.equal(app.places.includes("space"), false);
});

test("a success payload reads as a landed deploy", () => {
  const s = fold(undefined, delivery('{"status":"success","project":"api"}'));
  assert.equal(s.items.length, 1);
  assert.equal(s.items[0].status, "success");
  assert.equal(s.items[0].project, "api");
});

test("GitHub's `conclusion` and a bare `state` are understood too", () => {
  const a = fold(undefined, delivery('{"conclusion":"failure","repository":"web"}'));
  assert.equal(a.items[0].status, "failure");
  assert.equal(a.items[0].project, "web");
  const b = fold(undefined, delivery('{"state":"passed","name":"worker"}'));
  assert.equal(b.items[0].status, "passed");
});

test("a failure speaks up in the feed; a success stays a quiet action line", () => {
  const fail = app.groupFeedMessage(delivery('{"status":"failed","project":"api"}'));
  assert.match(fail.text, /api failed to deploy/);
  assert.ok(!fail.action, "a red build should be a real message, not a /me line");

  const ok = app.groupFeedMessage(delivery('{"status":"success","project":"api"}'));
  assert.match(ok.text, /deployed api/);
  assert.equal(ok.action, true, "a green build should not interrupt the conversation");
});

test("only a failure previews + lights the unread dot", () => {
  const red = delivery('{"status":"failed","project":"api"}');
  const green = delivery('{"status":"success","project":"api"}');
  assert.match(app.preview(red), /failed/);
  assert.equal(app.preview(green), null);
  assert.equal(app.unread(red), true);
  assert.equal(app.unread(green), false);
});

test("an unrecognised payload is still recorded, just without a verdict", () => {
  // An outside service's JSON is not a contract — unknown shapes must not vanish.
  const s = fold(undefined, delivery('{"weird":"shape"}'));
  assert.equal(s.items.length, 1);
  assert.equal(s.items[0].status, "");
  assert.equal(app.unread(delivery('{"weird":"shape"}')), false);
});

test("a non-JSON body doesn't throw — it just gets no verdict", () => {
  const s = fold(undefined, delivery("not json at all"));
  assert.equal(s.items.length, 1);
  assert.equal(s.items[0].status, "");
});

test("a base64 body is never JSON.parsed", () => {
  // body_b64 marks a non-UTF-8 body carried base64url; parsing it is nonsense.
  const s = fold(undefined, delivery("qw==", { body_b64: true }));
  assert.equal(s.items.length, 1);
  assert.equal(s.items[0].status, "");
});

test("an empty / missing req survives", () => {
  const e = { type: "webhooks.deploys", ts: 1, name: "x" }; // no req at all
  const s = fold(undefined, e);
  assert.equal(s.items.length, 1);
  assert.equal(s.items[0].method, "?");
});

test("re-folding the same message can't duplicate a row (meta.id)", () => {
  // Reopening a thread refolds its window; the fold must be idempotent.
  const e = delivery('{"status":"success","project":"api"}');
  let s = fold(undefined, e, { id: 42 });
  s = fold(s, e, { id: 42 });
  assert.equal(s.items.length, 1);
});

test("two distinct deliveries in the same millisecond both land", () => {
  // A ts-only id would collapse these — meta.id is why it doesn't.
  let s = fold(undefined, delivery('{"status":"success","project":"a"}'), { id: 1 });
  s = fold(s, delivery('{"status":"success","project":"b"}'), { id: 2 });
  assert.equal(s.items.length, 2);
  assert.deepEqual(
    s.items.map((i) => i.project),
    ["a", "b"],
  );
});

test("the board stays bounded, keeping the newest", () => {
  let s;
  for (let i = 1; i <= 25; i++) s = fold(s, delivery(`{"status":"success","project":"p${i}"}`), { id: i });
  assert.equal(s.items.length, 20, "KEEP caps the fold");
  assert.equal(s.items[s.items.length - 1].project, "p25", "newest is kept");
  assert.equal(s.items[0].project, "p6", "oldest is dropped");
});

test("someone else's webhook namespace is not ours to fold", () => {
  const other = { ...delivery('{"status":"failed"}'), type: "webhooks.github" };
  assert.equal(app.groupFeedMessage(other), null);
  const s = fold({ items: [] }, other);
  assert.equal(s.items.length, 0, "an unclaimed type must leave state untouched");
});

console.log(`\nALL PASSED (${passed})`);
