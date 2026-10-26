// 🤖 perf.test.mjs — web/static/perf.js: spans add up, cancel drops, and the
// slow ledger persists only when this browser opted in (the native ledger's
// consent gate, docs/native-perf.md).
import { test } from "node:test";
import assert from "node:assert";

const store = new Map();
globalThis.localStorage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => store.set(k, String(v)),
  removeItem: (k) => store.delete(k),
};
const { begin, lchatPerf } = await import("../web/static/perf.js");

const spin = (ms) => {
  const end = performance.now() + ms;
  while (performance.now() < end);
};

test("phases add up to the span and are labelled in order", () => {
  lchatPerf.clear();
  const s = begin("t.phases", 1000);
  spin(5);
  s.phase("a");
  spin(5);
  s.phase("b");
  const ms = s.end("path");
  const [e] = lchatPerf.recent("t.phases");
  assert.deepStrictEqual(e.phases.map(([l]) => l), ["a", "b"]);
  assert.ok(e.phases.reduce((n, [, m]) => n + m, 0) <= Math.round(ms) + 1);
  assert.strictEqual(e.detail, "path");
  assert.strictEqual(e.slow, false);
});

test("cancel and a second end record nothing more", () => {
  lchatPerf.clear();
  const a = begin("t.cancel");
  a.cancel();
  a.end();
  const b = begin("t.twice");
  b.end();
  b.end();
  assert.strictEqual(lchatPerf.recent("t.cancel").length, 0);
  assert.strictEqual(lchatPerf.recent("t.twice").length, 1);
});

test("slow entries persist only when opted in", () => {
  lchatPerf.clear();
  lchatPerf.enable(false);
  const a = begin("t.slow", 0);
  a.end();
  assert.strictEqual(lchatPerf.recent("t.slow")[0].slow, true);
  assert.strictEqual(lchatPerf.log().length, 0, "not opted in: memory only");
  lchatPerf.enable(true);
  begin("t.slow", 0).end();
  begin("t.fast", 1e9).end();
  assert.deepStrictEqual(lchatPerf.log().map((e) => e.name), ["t.slow"], "opted in: slow ones only");
  lchatPerf.enable(false);
});
