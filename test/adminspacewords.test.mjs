// 🤖 Tests for what Admin's Name and photo and Server pages say.
//   node --test test/adminspacewords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { held, majorOf, newer, pinned, spoken, tested, valid } from "../web/static/adminspacewords.js";

test("valid: a name of 1 to 60, and an address that could be one", () => {
  for (const ok of [{}, { name: "Harbour Choir" }, { name: "é".repeat(60) }, { name: "🎶".repeat(60) }, { contact: "" }, { email: "" }, { email: "hello@harbourchoir.example" }, { description: "" }]) assert.ok(valid(ok), JSON.stringify(ok));
  for (const no of [{ name: "" }, { name: "a".repeat(61) }, { contact: "a".repeat(61) }, { email: "hello" }, { email: "hello@choir" }, { email: "@choir.example" }, { email: "a b@choir.example" }, { email: "a".repeat(120) + "@b.c" }]) assert.ok(!valid(no), JSON.stringify(no));
});

test("a test notification counts devices", () => {
  assert.equal(tested(1), "Sent to 1 device.");
  assert.equal(tested(12), "Sent to 12 devices.");
  assert.equal(tested(0), "Sent to 0 devices.");
  assert.equal(tested(1200), `Sent to ${(1200).toLocaleString()} devices.`);
});

test("versions as they're said", () => {
  assert.equal(held(spoken("2.0.0", "abc")), "Version 2.0 is ready, and is waiting for you.");
  assert.equal(spoken("2.1.3", "abc"), "2.1.3");
  assert.equal(pinned(spoken("", "c7c211d6")), "This space is being kept on version c7c211d6, so updates aren’t installed.");
  assert.deepEqual(["0.12.0", "12.0.1", "", undefined, "dev"].map(majorOf), ["0", "12", "", "", ""]);
});

test("newer: only once the feed has been read, and only what isn't running", () => {
  const u = { build: "aaa", checked_at: 5, available_version: "bbb", available_semver: "2.0.0" };
  assert.equal(newer(u), "2.0");
  assert.equal(newer({ ...u, available_version: "aaa" }), "");
  assert.equal(newer({ ...u, checked_at: undefined }), "");
  assert.equal(newer({ ...u, available_semver: undefined }), "bbb");
  assert.equal(newer({ build: "aaa" }), "");
});
