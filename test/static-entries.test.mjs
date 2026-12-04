// 🤖 static-entries.test.mjs — the one rule the versioned-static import map
// (internal/staticetag/versioned.go) asks of the frontend.
//
// A page's <script type="module" src="/static/X.js"> entry file is loaded
// from /static/, and the server's import map points "/static/X.js" at
// itself. Every other module is loaded from /s/<version>/. So if a module
// imported an entry by a RELATIVE path ("./bootscene.js"), that path would
// resolve under /s/<version>/, and the page would run a second copy of the
// entry that shares none of the first copy's state. Importing an entry by
// its absolute "/static/X.js" path always reaches the one copy.
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join, relative, posix } from "node:path";
import { test } from "node:test";
import assert from "node:assert";

const ROOT = new URL("..", import.meta.url).pathname;
const STATIC = join(ROOT, "web/static");
const PAGES = join(ROOT, "web/pages");

function entries() {
  const out = new Set();
  for (const f of readdirSync(PAGES)) {
    const html = readFileSync(join(PAGES, f), "utf8");
    for (const m of html.matchAll(/<script type="module" src="\/static\/([^"]+)"/g)) out.add(m[1]);
  }
  return out;
}

function modules(dir = STATIC, acc = []) {
  for (const f of readdirSync(dir)) {
    const p = join(dir, f);
    if (statSync(p).isDirectory()) modules(p, acc);
    else if (/\.m?js$/.test(f)) acc.push(p);
  }
  return acc;
}

// Static `import … from "x"`, bare `import "x"`, and `import("x")` with a
// literal specifier.
function specifiers(src) {
  const re = /(?:^\s*import\s+(?:[^"';]*?\sfrom\s+)?|\bimport\(\s*)["']([^"']+)["']/gm;
  return [...src.matchAll(re)].map((m) => m[1]);
}

test("the pages load at least the known entry modules", () => {
  const e = entries();
  for (const f of ["shell.js", "bootscene.js", "join.js", "admin.js"]) assert.ok(e.has(f), f);
});

test("entry modules are only ever imported by their absolute /static/ path", () => {
  const e = entries();
  const bad = [];
  for (const file of modules()) {
    const here = posix.dirname(relative(STATIC, file).split("\\").join("/"));
    for (const spec of specifiers(readFileSync(file, "utf8"))) {
      if (!spec.startsWith(".")) continue;
      const target = posix.normalize(posix.join(here, spec));
      if (e.has(target)) bad.push(`${relative(ROOT, file)} imports "${spec}"; use "/static/${target}"`);
    }
  }
  assert.deepStrictEqual(bad, []);
});

test("the specifier reader sees relative, absolute and dynamic imports", () => {
  const src = `import { a } from "./a.js";\nimport "/static/b.js";\nconst c = () => import("../c.js");`;
  assert.deepStrictEqual(specifiers(src), ["./a.js", "/static/b.js", "../c.js"]);
});
