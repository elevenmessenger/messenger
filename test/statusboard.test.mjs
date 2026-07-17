// Tests for the Status board — the reference SPACE-WIDE webhook consumer.
//   node test/statusboard.test.mjs
//
// Like deploys, it folds a type it doesn't own the namespace of
// ("webhooks.status") and judges an outside monitor's JSON. What's specific here:
// it keeps the LATEST state PER SERVICE (a map, not a list), and it must stay
// unlisted so it doesn't flip /help's @everyone clause.
import assert from "node:assert/strict";
import { app } from "../web/static/apps/statusboard.js";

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

const report = (body, over = {}) => ({
  type: "webhooks.status",
  name: "Monitor",
  uid: "hookuser",
  ts: 1752710400000,
  hook: { id: "wh-s", ns: "status" },
  req: { method: "POST", path: "/", query: {}, headers: {}, body, ...over },
});

const fold = (state, event, meta = { id: 1 }) => app.reduce(state, event, meta);

test("claims exactly webhooks.status", () => {
  assert.deepEqual(app.types, ["webhooks.status"]);
});

test("space-placed but UNLISTED — reachable via /status, and /help stays clean", () => {
  // listed:false keeps it out of listedApps(), so apps.js's `spacey` — and thus
  // /help's @everyone clause — is unaffected (the regression webhook-monitor
  // caused). places:["space"] makes its one copy the space's (gif's model).
  assert.deepEqual(app.places, ["space"]);
  assert.equal(app.listed, false);
  assert.equal(typeof app.commands["/status"], "object");
});

test("silent in chat — no feed line, preview, or unread", () => {
  assert.equal(typeof app.groupFeedMessage, "undefined");
  assert.equal(typeof app.chatMessage, "undefined");
  assert.equal(typeof app.preview, "undefined");
  assert.equal(typeof app.unread, "undefined");
});

test("a report records a service and its normalised level", () => {
  const s = fold(undefined, report('{"service":"api","status":"operational"}'));
  assert.deepEqual(Object.keys(s.services), ["api"]);
  assert.equal(s.services.api.level, "up");
  assert.equal(s.services.api.state, "operational");
});

test("down/degraded/unknown map to distinct levels", () => {
  const down = fold(undefined, report('{"service":"api","status":"outage"}'));
  assert.equal(down.services.api.level, "down");
  const warn = fold(undefined, report('{"service":"api","status":"degraded"}'));
  assert.equal(warn.services.api.level, "warn");
  const unknown = fold(undefined, report('{"service":"api","status":"whatever"}'));
  assert.equal(unknown.services.api.level, "warn", "an unrecognised state reads as trouble, not health");
});

test("the LATEST report wins per service (a board, not a log)", () => {
  let s = fold(undefined, report('{"service":"api","status":"up"}'), { id: 1 });
  s = fold(s, report('{"service":"api","status":"down"}'), { id: 2 });
  assert.equal(Object.keys(s.services).length, 1, "same service updates in place");
  assert.equal(s.services.api.level, "down");
});

test("distinct services accumulate", () => {
  let s = fold(undefined, report('{"service":"api","status":"up"}'), { id: 1 });
  s = fold(s, report('{"name":"web","health":"up"}'), { id: 2 });
  assert.deepEqual(Object.keys(s.services).sort(), ["api", "web"]);
});

test("a payload with no service name still lands, under a placeholder", () => {
  const s = fold(undefined, report('{"status":"up"}'));
  assert.deepEqual(Object.keys(s.services), ["(unnamed)"]);
});

test("non-JSON and base64 bodies don't throw", () => {
  const a = fold(undefined, report("not json"));
  assert.equal(a.services["(unnamed)"].state, "");
  const b = fold(undefined, report("qw==", { body_b64: true }));
  assert.equal(b.services["(unnamed)"].state, "");
});

test("re-folding the same report can't change the board", () => {
  const e = report('{"service":"api","status":"up"}');
  let s = fold(undefined, e, { id: 7 });
  s = fold(s, e, { id: 7 });
  assert.equal(Object.keys(s.services).length, 1);
  assert.equal(s.services.api.level, "up");
});

test("someone else's namespace leaves the board untouched", () => {
  const other = { ...report('{"service":"api","status":"down"}'), type: "webhooks.github" };
  const s = fold({ services: {} }, other);
  assert.equal(Object.keys(s.services).length, 0);
});

console.log(`\nALL PASSED (${passed})`);
