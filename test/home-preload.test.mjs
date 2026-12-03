// 🤖 home-preload.test.mjs — keeps the home page's <link rel="modulepreload">
// list equal to home.js's real static import graph.
//
// Why the list exists: home.js's imports chain about ten modules deep, and a
// browser only discovers each level after fetching the one above it, so a
// cold load paid one round trip per level. Listing every module up front
// lets them all download in parallel (docs/home-modules.md § modulepreload).
// The cost is a hand-kept list; this test is what keeps it honest. When it
// fails, it prints the exact lines to add or remove.
//
// Static imports only: a module reached solely by import() (the archive
// screen, the phrase word list, Ed25519) is lazy on purpose and must NOT be
// preloaded, or the laziness is undone.
import { readFileSync } from "node:fs";
import { test } from "node:test";
import assert from "node:assert";

const STATIC = new URL("../home/web/static/", import.meta.url);
const PAGE = new URL("../home/web/pages/index.html", import.meta.url);

// The specifiers a module imports statically (`import … from "x";` or
// `import "x";`, single- or multi-line). import() calls are not matched.
export function staticImports(src) {
  const out = [];
  const re = /^\s*import\s+(?:[^"';]*?\sfrom\s+)?["']([^"']+)["'];/gm;
  for (let m; (m = re.exec(src));) out.push(m[1]);
  return out;
}

// "/static/x.js" or "./x.js" (relative to a module in /static/) → "x.js".
function rel(spec) {
  if (spec.startsWith("/static/")) return spec.slice("/static/".length);
  if (spec.startsWith("./")) return spec.slice(2);
  throw new Error("unexpected import specifier " + spec);
}

function bootGraph() {
  const seen = new Set();
  const queue = ["home.js"];
  while (queue.length) {
    const f = queue.shift();
    if (seen.has(f)) continue;
    seen.add(f);
    const src = readFileSync(new URL(f, STATIC), "utf8");
    for (const spec of staticImports(src)) {
      // A module in /static/vendor/ importing "./y.js" means vendor/y.js.
      const dir = f.includes("/") ? f.slice(0, f.lastIndexOf("/") + 1) : "";
      queue.push(spec.startsWith("./") ? dir + rel(spec) : rel(spec));
    }
  }
  return seen;
}

function preloaded() {
  const html = readFileSync(PAGE, "utf8");
  const out = new Set();
  for (const m of html.matchAll(/<link rel="modulepreload" href="\/static\/([^"]+)">/g)) out.add(m[1]);
  return out;
}

test("staticImports reads single-line, multi-line and bare imports, not import()", () => {
  const src = `import { a } from "/static/a.js";
import {
  b, c,
} from "./b.js";
import "/static/side.js";
const lazy = () => import("/static/lazy.js");
// import { no } from "/static/comment.js";`;
  assert.deepStrictEqual(staticImports(src), ["/static/a.js", "./b.js", "/static/side.js"]);
});

test("home page preloads exactly home.js's static import graph", () => {
  const want = bootGraph();
  const have = preloaded();
  const add = [...want].filter((f) => !have.has(f));
  const drop = [...have].filter((f) => !want.has(f));
  assert.ok(want.has("home.js") && want.size > 20, "graph walk found " + want.size + " modules");
  assert.deepStrictEqual({ add, drop }, { add: [], drop: [] },
    "update the modulepreload links in home/web/pages/index.html:\n" +
    add.map((f) => `  add:  <link rel="modulepreload" href="/static/${f}">`).join("\n") +
    (add.length && drop.length ? "\n" : "") +
    drop.map((f) => `  drop: <link rel="modulepreload" href="/static/${f}">`).join("\n"));
});

test("lazy modules stay out of the preload list", () => {
  const have = preloaded();
  for (const lazy of ["homearchive.js", "vendor/eff-large-wordlist.mjs", "vendor/noble-ed25519.mjs"]) {
    assert.ok(!have.has(lazy), lazy + " is loaded with import() on purpose; preloading it undoes that");
  }
});
