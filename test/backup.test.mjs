// Tests for the passkey-backup banner visibility rule.  node test/backup.test.mjs
import assert from "node:assert/strict";
import { backupBannerState } from "../web/static/backup.js";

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

const DAY = 24 * 60 * 60 * 1000;
const now = 1_700_000_000_000; // a fixed "now" so snooze comparisons are deterministic

await test("not enrolled + not snoozed → show", () => {
  assert.equal(backupBannerState({ enrolled: false, dismissed: false, snoozedUntil: 0, now }), "show");
});

await test("enrolled → hidden", () => {
  assert.equal(backupBannerState({ enrolled: true, dismissed: false, snoozedUntil: 0, now }), "hidden");
});

await test("snoozed in the future → hidden", () => {
  assert.equal(backupBannerState({ enrolled: false, dismissed: false, snoozedUntil: now + 7 * DAY, now }), "hidden");
});

await test("snooze expired → show", () => {
  assert.equal(backupBannerState({ enrolled: false, dismissed: false, snoozedUntil: now - DAY, now }), "show");
});

await test("permanently dismissed → hidden", () => {
  assert.equal(backupBannerState({ enrolled: false, dismissed: true, snoozedUntil: 0, now }), "hidden");
});

await test("enrolled wins even if the snooze has expired", () => {
  assert.equal(backupBannerState({ enrolled: true, dismissed: false, snoozedUntil: now - DAY, now }), "hidden");
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
