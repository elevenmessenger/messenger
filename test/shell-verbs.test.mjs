// 🤖 The verbs seam is an empty object until shell.js fills it, so a verb that
// nobody registered only shows up when somebody presses the button. A person's
// profile lost Message, Mute, Report and Block that way in #1781.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";

const dir = new URL("../web/static/", import.meta.url);
const files = readdirSync(dir, { recursive: true }).filter((f) => f.endsWith(".js"));
const code = (f) => readFileSync(new URL(f, dir), "utf8").replace(/^\s*\/\/.*$/gm, "");

// Most are registered by shell.js, a few by the module that owns them.
test("every verb the page's modules call is registered somewhere", () => {
  const registered = new Set();
  for (const f of files) {
    for (const [, list] of code(f).matchAll(/Object\.assign\(verbs, \{([\s\S]*?)\}\);/g)) {
      for (const name of list.replace(/\/\/.*$/gm, "").match(/\w+/g)) registered.add(name);
    }
  }
  assert.ok(registered.has("openThread"), "shell.js fills the registry");
  const missing = files.flatMap((f) => {
    const text = code(f);
    if (!/import \{ verbs \} from "[^"]*shellverbs\.js"/.test(text)) return [];
    const used = new Set([...text.matchAll(/\bverbs\.(\w+)/g)].map((m) => m[1]));
    return [...used].filter((v) => !registered.has(v)).map((v) => `${f}: ${v}`);
  });
  assert.deepEqual(missing, []);
});
