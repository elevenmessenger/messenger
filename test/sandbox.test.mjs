// Tests for the member-app sandbox (web/static/sandbox.js — the host side —
// and web/static/sandbox-frame.js — the in-frame runtime).
//   node test/sandbox.test.mjs
import test from "node:test";
import assert from "node:assert/strict";

import {
  addItem as hostAddItem,
  updateItem as hostUpdateItem,
  removeItem as hostRemoveItem,
  partitionByGrace as hostPartition,
  DONE_GRACE_MS as HOST_GRACE,
  defineApp,
  foldEvent,
  appStateFor,
  seedThread,
  takeSnapshot,
  resetThread,
  installMemberAppState,
  isAppType,
} from "../web/static/apps.js";
import {
  addItem,
  updateItem,
  removeItem,
  partitionByGrace,
  DONE_GRACE_MS,
  ALLOWED_IMPORTS,
  stripCode,
  transformModuleSource,
  evalMemberApp,
} from "../web/static/sandbox-frame.js";
import { validateManifest, cleanJSON, sanitizeAppEvent, registerMemberApp } from "../web/static/sandbox.js";

// ---- SDK drift pins: the sandbox copies must behave exactly like apps.js ----

test("sandbox SDK helpers match apps.js behaviour", () => {
  const list = [{ id: "a", n: 1 }];
  for (const [host, sand] of [
    [hostAddItem, addItem],
    [hostUpdateItem, updateItem],
    [hostRemoveItem, removeItem],
  ]) {
    assert.equal(typeof host, "function");
    assert.equal(typeof sand, "function");
  }
  assert.deepEqual(addItem(list, { id: "b" }), hostAddItem(list, { id: "b" }));
  assert.deepEqual(addItem(list, { id: "a" }), hostAddItem(list, { id: "a" })); // dedupe
  assert.deepEqual(updateItem(list, "a", { n: 2 }), hostUpdateItem(list, "a", { n: 2 }));
  assert.deepEqual(removeItem(list, "a"), hostRemoveItem(list, "a"));
  assert.equal(DONE_GRACE_MS, HOST_GRACE);
  const items = [{ id: 1, d: 0 }, { id: 2, d: 900 }, { id: 3, d: 100 }];
  assert.deepEqual(
    partitionByGrace(items, (i) => i.d, 1000, 500),
    hostPartition(items, (i) => i.d, 1000, 500),
  );
});

// ---- module transform -------------------------------------------------------

test("transformModuleSource rewrites the legal import and strips exports", () => {
  const out = transformModuleSource(
    `import { defineApp, addItem as add } from "../apps.js";\nexport const app = defineApp({});\nexport default app;\n`,
  );
  assert.match(out, /const \{ defineApp, addItem: add \} = __sdk;/);
  assert.match(out, /const app = defineApp/);
  assert.match(out, /const __defaultExport = app/);
  assert.doesNotMatch(out, /(^|[^\w$])export\s/);
});

test("transformModuleSource rejects contract violations", () => {
  assert.throws(() => transformModuleSource(`import { foldEvent } from "../apps.js";`), /not an allowed import/);
  assert.throws(() => transformModuleSource(`import { defineApp } from "../format.js";`), /apps\.js/);
  assert.throws(() => transformModuleSource(`import x from "https://evil.example/x.js";`), /apps\.js/);
  assert.throws(() => transformModuleSource(`const m = await import("x");`), /apps\.js/);
  assert.throws(() => transformModuleSource(""), /empty/);
  // Prose mentioning import in comments/strings is fine.
  transformModuleSource(`// never use import() here\nconst s = "import nothing";\nconst app = 1;`);
});

test("stripCode drops comments and string contents", () => {
  const out = stripCode(`const a = "import x"; // import y\n/* import z */ real();`);
  assert.doesNotMatch(out, /import/);
  assert.match(out, /real\(\)/);
});

// ---- evalMemberApp: real generated-app shape runs against the shim SDK ------

const NOTES_APP = `
import { defineApp, addItem, removeItem } from "../apps.js";
export const app = defineApp({
  name: "notes",
  title: "Notes",
  glyph: "📝",
  initialState: () => ({ items: [] }),
  events: {
    "notes.add": (s, e) => (e.id && e.text ? { items: addItem(s.items, { id: e.id, text: e.text }) } : s),
    "notes.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },
  render(state, el, ctx) {},
});
`;

test("evalMemberApp captures the spec and synthesises a working reducer", () => {
  const spec = evalMemberApp(NOTES_APP, "notes");
  assert.equal(spec.name, "notes");
  assert.deepEqual(spec.types, ["notes.add", "notes.remove"]);
  let s = spec.reduce(undefined, { type: "notes.add", id: "a", text: "hi" });
  s = spec.reduce(s, { type: "notes.add", id: "a", text: "hi" }); // idempotent
  assert.equal(s.items.length, 1);
  s = spec.reduce(s, { type: "unrelated.event" });
  assert.equal(s.items.length, 1);
  s = spec.reduce(s, { type: "notes.remove", id: "a" });
  assert.equal(s.items.length, 0);
});

test("evalMemberApp enforces the manifest name and single registration", () => {
  assert.throws(() => evalMemberApp(NOTES_APP, "other"), /does not match/);
  assert.throws(() => evalMemberApp(`const x = 1;`, "notes"), /never called defineApp/);
  assert.throws(
    () => evalMemberApp(`import { defineApp } from "../apps.js";\ndefineApp({name:"a"});\ndefineApp({name:"a"});`, "a"),
    /more than once/,
  );
});

// ---- manifest + event validation ---------------------------------------------

const MANIFEST = { v: 1, name: "notes", title: "Notes", glyph: "📝", types: ["notes.add", "notes.remove"] };

test("validateManifest accepts the good and names the bad", () => {
  assert.equal(validateManifest(MANIFEST), null);
  assert.match(validateManifest(null), /missing/);
  assert.match(validateManifest({ ...MANIFEST, v: 2 }), /version/);
  assert.match(validateManifest({ ...MANIFEST, name: "Bad Name" }), /name/);
  assert.match(validateManifest({ ...MANIFEST, title: "" }), /title/);
  assert.match(validateManifest({ ...MANIFEST, glyph: "" }), /glyph/);
  assert.match(validateManifest({ ...MANIFEST, scope: "shared" }), /personal/);
  assert.match(validateManifest({ ...MANIFEST, types: [] }), /types/);
  assert.match(validateManifest({ ...MANIFEST, types: ["other.add"] }), /prefixed/);
  assert.match(validateManifest({ ...MANIFEST, types: ["notes.<x>"] }), /bad event type/);
});

test("cleanJSON admits plain data and rejects the hostile", () => {
  assert.deepEqual(cleanJSON({ a: [1, "x", true, null] }), { a: [1, "x", true, null] });
  assert.equal(cleanJSON({ fn: () => {} }), undefined);
  assert.equal(cleanJSON({ n: NaN }), undefined);
  assert.equal(cleanJSON(JSON.parse('{"__proto__": {"polluted": 1}}')), undefined);
  assert.equal(cleanJSON({ constructor: 1 }), undefined);
  let deep = 1;
  for (let i = 0; i < 12; i++) deep = { deep };
  assert.equal(cleanJSON(deep), undefined);
});

test("sanitizeAppEvent enforces ownership, strips transport fields, clamps notices", () => {
  const types = MANIFEST.types;
  assert.equal(sanitizeAppEvent("notes", types, { type: "chat.msg", text: "spoof" }), null);
  assert.equal(sanitizeAppEvent("notes", types, { type: "notes.unknown" }), null);
  assert.equal(sanitizeAppEvent("notes", types, "nope"), null);
  const e = sanitizeAppEvent("notes", types, {
    type: "notes.add",
    id: "a",
    text: "hi",
    name: "Forged", // transport injects these — a frame must not choose them
    ts: 1,
    uid: "someone-else",
    notice: { title: "T".repeat(300), body: "B", actions: [{ type: "set_theme" }] },
  });
  assert.equal(e.type, "notes.add");
  assert.equal(e.name, undefined);
  assert.equal(e.ts, undefined);
  assert.equal(e.uid, undefined);
  assert.equal(e.notice.title.length, 120);
  assert.equal(e.notice.actions, undefined);
  // Oversized events are refused outright.
  assert.equal(sanitizeAppEvent("notes", types, { type: "notes.add", big: "x".repeat(40000) }), null);
});

// ---- host proxy: queue fold + frame-state install + snapshot round-trip -------

test("registerMemberApp registers a queueing proxy; frame state installs and trims", () => {
  const res = registerMemberApp({ id: "app-t1", manifest: MANIFEST, source: NOTES_APP, author: "Ana" });
  assert.equal(res.ok, true, res.reason);
  assert.equal(isAppType("notes.add"), true);

  const tid = "thread-sandbox-test";
  resetThread(tid);
  foldEvent(tid, { type: "notes.add", id: "a", text: "one", ts: 5 }, { id: 101, ts: 5 });
  foldEvent(tid, { type: "notes.add", id: "b", text: "two", ts: 6 }, { id: 102, ts: 6 });
  let st = appStateFor(tid, "notes");
  assert.equal(st.pend.length, 2);
  assert.equal(st.v, null);
  // Same server message id folds once (framework dedupe).
  foldEvent(tid, { type: "notes.add", id: "b", text: "two", ts: 6 }, { id: 102, ts: 6 });
  assert.equal(appStateFor(tid, "notes").pend.length, 2);

  // The frame reports its fold through id 101 → v swaps in, pend trims.
  installMemberAppState(tid, "notes", { items: [{ id: "a", text: "one" }] }, 101);
  st = appStateFor(tid, "notes");
  assert.deepEqual(st.v.items, [{ id: "a", text: "one" }]);
  assert.equal(st.vUpTo, 101);
  assert.equal(st.pend.length, 1);
  assert.equal(st.pend[0].meta.id, 102);

  // Snapshot → seed round-trips the {v, vUpTo, pend} wrapper unchanged.
  const snap = takeSnapshot(tid);
  assert.equal(snap.upTo, 102);
  resetThread(tid);
  seedThread(tid, snap.states, snap.upTo);
  const seeded = appStateFor(tid, "notes");
  assert.deepEqual(seeded, st);

  // installMemberAppState is gated on the memberApp marker: a non-sandbox app
  // can't have its state swapped through this doorway.
  defineApp({ name: "plainapp-sbtest", title: "x", glyph: "x", scope: "personal", initialState: () => ({ n: 1 }), events: { "plainapp-sbtest.e": (s) => s } });
  foldEvent(tid, { type: "plainapp-sbtest.e" }, { id: 103, ts: 1 });
  installMemberAppState(tid, "plainapp-sbtest", { hacked: true }, 103);
  assert.equal(appStateFor(tid, "plainapp-sbtest").hacked, undefined);
});

test("installMemberAppState preserves the `lost` overflow flag", () => {
  const manifest = { v: 1, name: "lossyapp", title: "L", glyph: "L", types: ["lossyapp.e"] };
  const res = registerMemberApp({ id: "app-lost1", manifest, source: NOTES_APP.replace(/notes/g, "lossyapp") });
  assert.equal(res.ok, true, res.reason);
  const tid = "thread-lost";
  resetThread(tid);
  // Simulate an overflow having set lost on the stored state.
  seedThread(tid, { lossyapp: { v: null, vUpTo: 0, pend: [{ e: { type: "lossyapp.e" }, meta: { id: 5 } }], lost: true } }, 0);
  // A frame state report must NOT wipe the flag.
  installMemberAppState(tid, "lossyapp", { done: true }, 5);
  assert.equal(appStateFor(tid, "lossyapp").lost, true, "lost flag erased by state install");
});

test("registerMemberApp refuses collisions and double registration", () => {
  assert.equal(registerMemberApp({ id: "app-t1", manifest: MANIFEST, source: NOTES_APP }).reason, "already registered");
  assert.match(registerMemberApp({ id: "app-t2", manifest: MANIFEST, source: NOTES_APP }).reason, /already exists/);
  // A manifest claiming another app's event types is refused even under a
  // fresh name.
  assert.match(
    registerMemberApp({
      id: "app-t4",
      manifest: { ...MANIFEST, name: "notes2", types: ["notes2.ok", "notes.add"] },
      source: NOTES_APP,
    }).reason,
    /prefixed/,
  );
});
