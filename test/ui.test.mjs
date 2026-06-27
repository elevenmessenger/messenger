// Tests for composer key handling.  node test/ui.test.mjs
import assert from "node:assert/strict";
import { shouldSend } from "../web/static/ui.js";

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

await test("desktop: Enter sends", () => {
  assert.equal(shouldSend({ key: "Enter", shiftKey: false }, false), true);
});

await test("desktop: Shift+Enter is a newline (does not send)", () => {
  assert.equal(shouldSend({ key: "Enter", shiftKey: true }, false), false);
});

await test("mobile: Enter is a newline (does not send)", () => {
  assert.equal(shouldSend({ key: "Enter", shiftKey: false }, true), false);
});

await test("mobile: Shift+Enter is a newline (does not send)", () => {
  assert.equal(shouldSend({ key: "Enter", shiftKey: true }, true), false);
});

await test("other keys never send", () => {
  assert.equal(shouldSend({ key: "a", shiftKey: false }, false), false);
  assert.equal(shouldSend({ key: "Tab", shiftKey: false }, false), false);
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
