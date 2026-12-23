// 🤖 The notes Apple's beta reviewers read (ios/review-notes.mjs).
//   node --test test/review-notes.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { checkReviewLink, fillNotes, maskLinks } from "../ios/review-notes.mjs";

const LINK = "https://space.example/ask#l=abcdefghijklmnop";
const answer = (body, ok = true) => async () => ({ ok, json: async () => body });

test("a link's secret part never reaches the output", () => {
  const s = maskLinks(`Copy this:\n  ${LINK}\nor https://space.example/join/x#e1.secret.`);
  assert.ok(!s.includes("abcdefgh") && !s.includes("secret"), s);
  assert.ok(s.includes("space.example/… (link hidden)"));
});

test("the committed notes take one link, and carry none of their own", () => {
  const words = readFileSync(new URL("../ios/testflight-review-notes.txt", import.meta.url), "utf8");
  assert.ok(!/https?:/.test(words), "the link is private: it's filled in when the notes are sent");
  const filled = fillNotes(words, LINK + "~$&");
  assert.ok(filled.includes(LINK + "~$&") && !filled.includes("{{"));
  assert.ok(filled.length <= 4000, "Apple's limit");
  assert.throws(() => fillNotes("no place for it", LINK), /exactly one/);
});

test("only a link that lets a reviewer straight in is sent", async () => {
  const good = { ok: true, approval: "auto", seats_full: false };
  assert.equal(await checkReviewLink(LINK, answer(good)), "space.example");
  await assert.rejects(checkReviewLink("nope", answer(good)), /doesn't hold a link/);
  await assert.rejects(checkReviewLink("https://space.example/join/x#e1.abc", answer(good)), /works only once/);
  await assert.rejects(checkReviewLink(LINK, answer({ ok: false, reason: "expired" })), /isn't open: expired/);
  await assert.rejects(checkReviewLink(LINK, answer({}, false)), /isn't open/);
  await assert.rejects(checkReviewLink(LINK, answer({ ...good, approval: "manual" })), /asks an admin/);
  await assert.rejects(checkReviewLink(LINK, answer({ ...good, seats_full: true })), /full/);
});
