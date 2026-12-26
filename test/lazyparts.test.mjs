// 🤖 lazyparts.test.mjs: every surface that's fetched when it's first opened
// has a full row in PARTS (web/static/lazyparts.js), and a fetch that failed
// is made again. A file missing from its row could still fail inside the
// import, which some browsers can't put right without a reload.
//   node --test test/lazyparts.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { PARTS, fetchFiles, fetchFirst } from "../web/static/lazyparts.js";
import { lazyFns } from "../web/static/lazymod.js";

const STATIC = new URL("../web/static/", import.meta.url);
const read = (file) => readFileSync(new URL(file, STATIC), "utf8");
const at = (spec, from) => spec.startsWith("/static/") ? spec.slice(8) : new URL(spec, new URL(from, STATIC)).href.slice(STATIC.href.length);

// load adds a file and everything it imports, the way the browser would.
function load(file, into = new Set()) {
  if (into.has(file)) return into;
  into.add(file);
  for (const m of read(file).matchAll(/^(?:import|export)\b[^;="']*?["']([^"']+\.m?js)["']/gm)) load(at(m[1], file), into);
  return into;
}

test("each surface's row is what the chats haven't loaded", () => {
  const chats = load("shell.js");
  assert.ok(chats.has("apps/chat.js") && chats.size > 50, "found what the chats load");
  const want = {};
  for (const file of [...readdirSync(new URL("apps/", STATIC)).filter((f) => f.endsWith(".js")).map((f) => "apps/" + f), "lazysurfaces.js"])
    for (const [, name, spec] of read(file).matchAll(/^\s*(?:render: lazyRender\()?"([a-z]+)", \(\) => import\("([^"]+)"\)/gm))
      want[name] = [...load(at(spec, file))].filter((f) => !chats.has(f)).sort();
  want.adminpage = [...load("adminpage.js")].filter((f) => !chats.has(f)).sort(); // adminway.js fetches it itself
  const row = ([name, files]) => `  ${name}: ${JSON.stringify(files).replaceAll(",", ", ")},`;
  const rows = Object.entries(want).sort().map(row).join("\n");
  assert.equal(Object.keys(want).length, 14, "every lazyRender and lazyFns was found, and Admin's page");
  assert.equal(Object.entries(PARTS).map(row).join("\n"), rows, "PARTS in web/static/lazyparts.js should be:\n" + rows + "\n");
});

test("nothing is fetched on its own that isn't in PARTS", () => {
  for (const file of ["shell.js", ...load("shell.js")])
    for (const m of read(file).matchAll(/lazy(?:Fns|Render)\(\s*(\S+?),/g)) {
      if (m[1] === "name") continue; // the functions themselves
      assert.ok(PARTS[JSON.parse(m[1])], `${file}: ${m[1]} has no row`);
    }
});

test("a file that didn't arrive is asked for again, and nothing is imported until all have", async () => {
  const asked = [];
  let imports = 0, broken = PARTS.newchat.at(-1);
  globalThis.fetch = async (url) => {
    asked.push(url);
    if (url.endsWith(broken)) throw new TypeError("offline");
    return new Response("//");
  };
  const quiet = console.error;
  console.error = () => {};
  try {
    const { open } = lazyFns("newchat", async () => { imports++; return { open: (x) => "opened " + x }; }, ["open"]);
    await assert.rejects(open("a"), /offline/);
    assert.equal(imports, 0);
    broken = "nothing";
    asked.length = 0;
    assert.equal(await open("b"), "opened b");
    assert.equal(asked.length, PARTS.newchat.length);
    await open("c");
    assert.deepEqual([imports, asked.length], [1, PARTS.newchat.length], "once is enough");
    globalThis.fetch = async () => ({ ok: false, status: 502 });
    await assert.rejects(fetchFirst("newchat", () => assert.fail("imported")), /502/);
    assert.equal(await fetchFirst("somebody's own app", async () => "theirs"), "theirs");
  } finally {
    console.error = quiet;
  }
});

test("the limit is on hearing nothing, not on the whole of it", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const settle = () => new Promise((r) => setImmediate(r));
  const pass = async (ms) => { t.mock.timers.tick(ms); await settle(); };
  const open = {}; // the files being sent, by name
  globalThis.fetch = async (url, { signal }) => new Response(new ReadableStream({
    start(c) {
      const name = url.split("/").pop();
      open[name] = c;
      signal.addEventListener("abort", () => { open[name] = "let go"; c.error(signal.reason); });
    },
  }));
  const start = () => {
    const got = { state: "waiting" };
    fetchFiles(["a.js", "b.js"], 20_000).then(() => (got.state = "here"), (e) => (got.state = e.message));
    return got;
  };
  const piece = async (name) => { open[name].enqueue(new Uint8Array(1)); await settle(); };

  // A piece every 19 seconds for over three minutes, all of it in one file.
  let got = start();
  await settle();
  for (let i = 0; i < 10; i++) { await pass(19_000); await piece("a.js"); }
  assert.equal(got.state, "waiting");
  open["a.js"].close();
  await pass(19_000);
  assert.equal(got.state, "waiting", "the end of a file is something heard too");
  await piece("b.js");
  open["b.js"].close();
  await settle();
  assert.equal(got.state, "here");
  await pass(60_000);

  // One that stops half way, though the other is finished.
  got = start();
  await settle();
  await piece("b.js");
  open["a.js"].close();
  await settle();
  await pass(19_999);
  assert.equal(got.state, "waiting");
  await pass(1);
  assert.match(got.state, /nothing heard/);
  assert.equal(open["b.js"], "let go", "or asking again could wait on it");

  // The other surfaces have no limit: their message would show this error.
  got = { state: "waiting" };
  fetchFiles(["c.js"]).then(() => (got.state = "here"), (e) => (got.state = e.message));
  await pass(600_000);
  assert.equal(got.state, "waiting");
});
