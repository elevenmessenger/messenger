// Tests for the open-join-link helpers.  node --test test/knock.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  parseJoinLinkFragment,
  buildJoinLinkFragment,
  joinLinkURL,
  joinLinkClosedMessage,
  knockPollDelay,
  knockStash,
  readKnockStash,
  KNOCK_STASH_TTL,
  groupListText,
  openLinkWarning,
  linkJoinLine,
  seatsFullNotice,
  joinsLabel,
} from "../web/static/knock.js";

const L = "AbCdEfGhIjKlMnOpQrStUvWxYz012345-_abcdefghi";

test("fragment round-trips with and without a branding key", () => {
  assert.deepEqual(parseJoinLinkFragment(buildJoinLinkFragment(L)), { L, b: "" });
  assert.deepEqual(parseJoinLinkFragment(buildJoinLinkFragment(L, "abcdefgh23")), { L, b: "abcdefgh23" });
  assert.equal(joinLinkURL("https://x.11ch.at", L), `https://x.11ch.at/ask#l=${L}`);
});

test("non-link fragments fall through to the invite path", () => {
  assert.equal(parseJoinLinkFragment(""), null);
  assert.equal(parseJoinLinkFragment("e1.secret~Sam"), null);
  assert.equal(parseJoinLinkFragment("l="), null);
  assert.equal(parseJoinLinkFragment("l=short"), null);
  assert.equal(parseJoinLinkFragment("l=" + L + "<script>"), null);
});

test("a malformed branding key is dropped, not fatal", () => {
  assert.deepEqual(parseJoinLinkFragment(`l=${L}~NOT-A-KEY`), { L, b: "" });
});

test("closed-link copy covers each server reason", () => {
  assert.match(joinLinkClosedMessage("expired"), /expired/);
  assert.match(joinLinkClosedMessage("full"), /limit/);
  assert.match(joinLinkClosedMessage("closed"), /isn't taking requests/);
  assert.match(joinLinkClosedMessage(undefined), /isn't taking requests/);
});

test("polling eases off over time", () => {
  assert.equal(knockPollDelay(0), 4000);
  assert.equal(knockPollDelay(5 * 60 * 1000), 15000);
  assert.equal(knockPollDelay(2 * 60 * 60 * 1000), 60000);
});

test("the stash resumes only for the same live link", () => {
  const now = 1_700_000_000_000;
  const json = knockStash({ link: L, token: "t", pub: "p", priv: "k", name: "Sam", now });
  assert.equal(readKnockStash(json, L, now + 1000).name, "Sam");
  assert.equal(readKnockStash(json, "other-link-id-0000000", now), null);
  assert.equal(readKnockStash(json, L, now + KNOCK_STASH_TTL + 1), null);
  assert.equal(readKnockStash("{not json", L, now), null);
  assert.equal(readKnockStash(JSON.stringify({ link: L, at: now }), L, now), null);
});

test("join counts pluralise and localise", () => {
  assert.equal(joinsLabel(0, 0, "en"), "No one has joined yet");
  assert.equal(joinsLabel(1, 0, "en"), "1 join");
  assert.equal(joinsLabel(1204, 0, "en"), "1,204 joins");
  assert.equal(joinsLabel(3, 50, "en"), "3 of 50 joins used");
  assert.equal(joinsLabel(0, 1, "en"), "0 of 1 join used");
});

test("open-mode warning names the groups in prose", () => {
  assert.equal(groupListText([]), "");
  assert.equal(groupListText(["general"]), "#general");
  assert.equal(groupListText(["general", "#races"]), "#general and #races");
  assert.equal(groupListText(["a", "b", "c"]), "#a, #b and #c");
  assert.match(openLinkWarning(["general", "races"]), /read #general and #races, including what was said before they arrived/);
  assert.match(openLinkWarning([]), /won't be in any group/);
  assert.doesNotMatch(openLinkWarning(["general"]), / — /); // no em dashes in UI copy
});

test("recent-join line and seats notice", () => {
  assert.equal(linkJoinLine("Sam", "Newsletter"), "Sam joined from the Newsletter link.");
  assert.equal(linkJoinLine("", "Newsletter"), "Someone new joined from the Newsletter link.");
  assert.match(seatsFullNotice(1, "en"), /All 1 paid seat is taken/);
  assert.match(seatsFullNotice(1204, "en"), /All 1,204 paid seats are taken/);
});
