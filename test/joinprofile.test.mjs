// 🤖 The shared join name step's round trip: home's encoder
// (home/web/static/joinreturn.js) against the space's decoder
// (web/static/prejoin.js). Two services, two copies of a tiny codec — this
// pins them together.  node --test test/joinprofile.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  encodeJoinProfile, withReturnMarks, parseJoinContext, stashJoinReturn, readJoinContextStash,
  validJoinReturn, cleanPersonName,
} from "../home/web/static/joinreturn.js";
import {
  readReturnProfile, joinContextParams, homeSigninURL, homeSupportsJoinProfile, homeSupportsSigninFirst,
} from "../web/static/prejoin.js";

const RET = "https://cnz.11ch.at/join/join?su=n1";

test("a name and note survive the trip, unicode included", () => {
  const url = withReturnMarks(RET, { key: true, home: "https://elevenmessenger.com", profile: { name: "Siobhán Ó Ríordáin", note: "Tuesday group 🏃\nhi" } });
  const u = new URL(url);
  assert.deepEqual(readReturnProfile(u.hash), { name: "Siobhán Ó Ríordáin", note: "Tuesday group 🏃\nhi" });
});

test("the profile rides the fragment, never the query", () => {
  const u = new URL(withReturnMarks(RET, { anon: true, profile: { name: "Sam", note: "secret-ish" } }));
  assert.equal(u.searchParams.get("anon"), "1");
  assert.ok(!u.search.includes("Sam") && !u.search.includes("secret"));
  assert.ok(u.hash.startsWith("#jp="));
});

test("no name, no fragment", () => {
  assert.equal(new URL(withReturnMarks(RET, { profile: { name: "   " } })).hash, "");
  assert.equal(new URL(withReturnMarks(RET, {})).hash, "");
});

test("the space re-cleans and caps what it receives", () => {
  const forged = "#jp=" + Buffer.from(JSON.stringify({ n: "A\u0000B‮" + "x".repeat(50), t: "y".repeat(400) })).toString("base64url");
  const p = readReturnProfile(forged);
  assert.equal(p.name.length, 32);
  assert.ok(!/[\u0000‮]/.test(p.name));
  assert.equal(p.note.length, 280);
  assert.equal(readReturnProfile("#jp=" + Buffer.from(JSON.stringify({ n: "" })).toString("base64url")), null);
  assert.equal(readReturnProfile("#jp=!!"), null);
  assert.equal(readReturnProfile("#e1.secret"), null);
  assert.equal(readReturnProfile(""), null);
  assert.equal(cleanPersonName("  Sam   R  "), "Sam R");
});

test("the space asks for the step, and home reads the ask back", () => {
  assert.equal(joinContextParams({ askName: true }), "&jp=1");
  assert.equal(joinContextParams({ askName: true, askNote: true }), "&jp=1&jq=1");
  assert.equal(joinContextParams({ askNote: true }), "", "a note never comes without the name");
  const door = new URL(homeSigninURL("https://elevenmessenger.com", "https://cnz.11ch.at", "/ask", "n1", { name: "Riverside", askName: true, askNote: true }));
  const ctx = parseJoinContext(door.hash);
  assert.equal(ctx.url, "https://cnz.11ch.at/ask?su=n1");
  assert.equal(ctx.askName, true);
  assert.equal(ctx.askNote, true);
  const back = readJoinContextStash(stashJoinReturn(ctx.url, 1000, ctx), 2000);
  assert.equal(back.askName, true);
  assert.equal(back.askNote, true);
});

test("home lets a sign-in return to the open join link page", () => {
  assert.ok(validJoinReturn("https://cnz.11ch.at/ask?su=n1"));
  assert.ok(!validJoinReturn("https://cnz.11ch.at/asking?su=n1"));
  assert.ok(!validJoinReturn("https://cnz.11ch.at/ask/../admin"));
});

test("contract versions: v2 home still signs in, v3 also names", () => {
  assert.equal(homeSupportsSigninFirst({ join_return: 2 }), true);
  assert.equal(homeSupportsJoinProfile({ join_return: 2 }), false);
  assert.equal(homeSupportsJoinProfile({ join_return: 3 }), true);
  assert.equal(encodeJoinProfile({ name: "Sam" }).includes("="), false, "base64url, unpadded");
});
