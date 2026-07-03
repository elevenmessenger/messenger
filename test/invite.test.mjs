// Tests for the invite-link fragment codec.  node test/invite.test.mjs
import assert from "node:assert/strict";
import {
  parseInviteFragment,
  buildInviteFragment,
  hasInviteFingerprint,
  INVITE_PREFIX,
} from "../web/static/invite.js";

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

await test("parse: new format without name", () => {
  assert.deepEqual(parseInviteFragment("e1.abc123"), { T: "abc123", name: "" });
});

await test("parse: new format with name", () => {
  assert.deepEqual(parseInviteFragment("e1.abc123~Paul"), { T: "abc123", name: "Paul" });
});

await test("parse: legacy unprefixed without name", () => {
  assert.deepEqual(parseInviteFragment("abc123"), { T: "abc123", name: "" });
});

await test("parse: legacy unprefixed with name", () => {
  assert.deepEqual(parseInviteFragment("abc123~Paul"), { T: "abc123", name: "Paul" });
});

await test("parse: URL-encoded name", () => {
  assert.deepEqual(parseInviteFragment("e1.abc~Paul%20Campbell"), { T: "abc", name: "Paul Campbell" });
});

await test("parse: URL-encoded unicode name", () => {
  assert.deepEqual(parseInviteFragment("e1.abc~Zo%C3%AB%20%E2%9C%A8"), { T: "abc", name: "Zoë ✨" });
});

await test("parse: undecodable percent sequence -> empty name", () => {
  assert.deepEqual(parseInviteFragment("e1.abc~%E0%A4%A"), { T: "abc", name: "" });
});

await test("parse: empty input", () => {
  assert.deepEqual(parseInviteFragment(""), { T: "", name: "" });
});

await test("parse: null/undefined input", () => {
  assert.deepEqual(parseInviteFragment(null), { T: "", name: "" });
  assert.deepEqual(parseInviteFragment(undefined), { T: "", name: "" });
});

await test("build: carries the fingerprint", () => {
  assert.equal(buildInviteFragment("abc123"), INVITE_PREFIX + "abc123");
  assert.ok(hasInviteFingerprint(buildInviteFragment("abc123", "Paul")));
});

await test("build: round-trips without name", () => {
  assert.deepEqual(parseInviteFragment(buildInviteFragment("abc123")), { T: "abc123", name: "" });
});

await test("build: round-trips with name", () => {
  assert.deepEqual(parseInviteFragment(buildInviteFragment("abc123", "Paul Campbell")), {
    T: "abc123",
    name: "Paul Campbell",
  });
});

await test("build: round-trips a unicode name (incl. ~ in the name)", () => {
  // "~" in a name must survive: encodeURIComponent leaves it bare, but the
  // parser splits on the FIRST tilde, so the separator still wins.
  assert.deepEqual(parseInviteFragment(buildInviteFragment("T", "Zoë ~ ✨")), { T: "T", name: "Zoë ~ ✨" });
});

await test("hasInviteFingerprint: new links yes, legacy and junk no", () => {
  assert.equal(hasInviteFingerprint("e1.abc123"), true);
  assert.equal(hasInviteFingerprint("abc123"), false);
  assert.equal(hasInviteFingerprint(""), false);
  assert.equal(hasInviteFingerprint(null), false);
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
