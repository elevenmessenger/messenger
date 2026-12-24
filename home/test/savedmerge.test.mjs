// 🤖 savedmerge.test.mjs: a space's key is never lost when two copies of the
// saved list meet, and what the person did in a tab still counts. In a real
// browser: saved-keys.browser.mjs.
import test from "node:test";
import assert from "node:assert/strict";
import { asksFirst, hasKey, keyed, mergeSaved, placed, withEnrolled, withStub } from "../web/static/savedmerge.js";
import { addTombstone, setArchived, toggleStar } from "../web/static/serverlist.js";

const A = "https://a.test", B = "https://b.test", C = "https://c.test", D = "https://d.test";
const cred = (k) => ({ token: "t" + k, userPub: "p" + k, userPriv: "k" + k });
const sp = (url, k, more = {}) => ({ url, name: k, credentials: cred(k), ...more });
const stub = (url) => ({ url, setup: url + "/join/setup#x", setupAt: 1 });
const urls = (r) => r.servers.map((s) => s.url);
const get = (r, url) => r.servers.find((s) => s.url === url);

test("a key is a token and a private key, not an empty shell", () => {
  assert.equal(hasKey(sp(A, "a")), true);
  for (const no of [null, stub(A), { url: A, credentials: {} }, { url: A, credentials: { token: "t" } }]) assert.equal(hasKey(no), false);
});

test("a tab that still has the bare address keeps the key saved elsewhere", () => {
  const was = [stub(A), sp(B, "b")];
  const theirs = { servers: [sp(A, "a"), sp(B, "b")] };
  for (const ours of [toggleStar(was, B), toggleStar(was, A), [was[1], was[0]], setArchived(was, A, true)]) {
    const out = mergeSaved({ theirs, ours: { servers: ours }, was });
    assert.deepEqual(get(out, A).credentials, cred("a"));
    assert.equal(get(out, A).name, "a");
    assert.equal("setup" in get(out, A), false);
    assert.deepEqual(urls(out), ours.map((s) => s.url), "in the order left here");
    for (const flag of ["starred", "archived"])
      assert.equal(!!get(out, A)[flag], !!ours.find((s) => s.url === A)[flag], flag);
  }
});

test("without knowing what this tab loaded, it still can't lose a key", () => {
  const out = mergeSaved({ theirs: { servers: [sp(A, "a")] }, ours: { servers: [stub(A)] } });
  assert.deepEqual(get(out, A).credentials, cred("a"));
});

test("a key replaced elsewhere isn't put back by an older copy", () => {
  const was = [sp(A, "old"), sp(B, "b")];
  const out = mergeSaved({ theirs: { servers: [sp(A, "new"), sp(B, "b")] }, ours: { servers: toggleStar(was, A) }, was });
  assert.deepEqual(get(out, A), sp(A, "new", { starred: true }));
});

test("a key only this tab has goes in", () => {
  const out = mergeSaved({ theirs: { servers: [{ ...stub(A), starred: true }] }, ours: { servers: [sp(A, "a")] }, was: [stub(A)] });
  assert.deepEqual(get(out, A), sp(A, "a", { starred: true }));
});

test("what didn't change here is taken from the saved list", () => {
  const was = [sp(A, "a", { starred: true }), sp(B, "b"), sp(C, "c")];
  const theirs = { servers: [sp(C, "c", { starred: true }), sp(A, "a"), sp(B, "b"), sp(D, "d")] };
  assert.deepEqual(mergeSaved({ theirs, ours: { servers: was }, was }).servers, theirs.servers);
  const starred = mergeSaved({ theirs, ours: { servers: toggleStar(was, B) }, was });
  assert.deepEqual(starred.servers.filter((s) => s.starred).map((s) => s.url), [C, B], "one star from each side");
  assert.ok(get(starred, D), "a space added elsewhere stays");
});

test("archived spaces stay behind the others", () => {
  const was = [sp(A, "a"), sp(B, "b"), sp(C, "c", { archived: true })];
  const out = mergeSaved({ theirs: { servers: [...was, sp(D, "d")] }, ours: { servers: [was[1], was[0], was[2]] }, was });
  assert.deepEqual(urls(out), [B, A, D, C]);
});

test("a space removed here stays removed, key or not", () => {
  const was = [stub(A), sp(B, "b")];
  const out = mergeSaved({ theirs: { servers: [sp(A, "a"), sp(B, "b")] },
    ours: { servers: [was[1]], removed: addTombstone(undefined, A, 5) }, was });
  assert.deepEqual(urls(out), [B]);
  assert.deepEqual(out.removed, [{ url: A, ts: 5 }]);
});

test("a removal elsewhere loses to a space still on this tab's list", () => {
  const out = mergeSaved({ theirs: { servers: [], removed: [{ url: A, ts: 5 }] }, ours: { servers: [sp(A, "a")] }, was: [sp(A, "a")] });
  assert.deepEqual(out, { servers: [sp(A, "a")], removed: [] });
});

test("a space's own save: the new key, and the name, star and archive already there", () => {
  const list = [sp(B, "b"), sp(A, "old", { archived: true, name: "Choir" })];
  const nameless = { url: A, name: "", credentials: cred("new") };
  assert.deepEqual(withEnrolled(list, nameless), [list[0], { url: A, name: "Choir", archived: true, credentials: cred("new") }]);
  assert.equal(withEnrolled(list, sp(A, "Renamed"))[1].name, "Renamed");
  assert.deepEqual(withEnrolled([{ ...stub(A), starred: true }], sp(A, "a")), [sp(A, "a", { starred: true })]);
  assert.deepEqual(withEnrolled(undefined, nameless), [nameless]);
  assert.deepEqual(withEnrolled(list, { url: A, name: "Fake" }), list, "one with no key changes nothing");
});

test("the same key from another browser: no question, and only the token changes", () => {
  const theirs = sp(A, "a", { starred: true, archived: true, name: "Choir", later: 1 });
  Object.assign(theirs.credentials, { name: "Sam", also: 2 });
  const comes = { url: A, name: "Renamed", starred: false, credentials: { ...cred("a"), token: "new", name: "S" } };
  const list = [sp(B, "b"), theirs, sp(C, "c")];
  assert.equal(asksFirst(theirs, comes), false);
  const out = withEnrolled(list, comes);
  assert.deepEqual(out, [list[0], { ...theirs, credentials: { ...theirs.credentials, token: "new" } }, list[2]]);
  assert.equal(theirs.credentials.token, "ta", "the copy it was given is left alone");
  // A name is filled in if the list had none, and a star can't come from a link.
  const { name, ...nameless } = sp(A, "a");
  assert.deepEqual(withEnrolled([nameless], { ...comes, starred: true }), [sp(A, "a", { name: "Renamed", credentials: { ...cred("a"), token: "new" } })]);
  // With both kinds of key, and both the same.
  const pq = (e, userPqPriv) => ({ ...e, credentials: { ...e.credentials, userPqPriv } });
  assert.equal(asksFirst(pq(theirs, "S"), pq(comes, "S")), false);
  assert.equal(withEnrolled([pq(theirs, "S")], pq(comes, "S"))[0].credentials.userPqPriv, "S");
});

test("any other key asks first", () => {
  const pq = (e, userPqPriv) => ({ ...e, credentials: { ...e.credentials, userPqPriv } });
  const held = sp(A, "a"), other = { url: A, credentials: { ...cred("a"), token: "new" } };
  assert.equal(asksFirst(held, sp(A, "b")), true);
  // Half a match isn't one, and neither is a space or a name in common.
  for (const half of [{ userPriv: "kb" }, { userPub: "pb" }, { userPub: "" }]) {
    const e = { ...held, credentials: { ...other.credentials, ...half } };
    assert.equal(asksFirst(held, e), true, JSON.stringify(half));
    assert.deepEqual(withEnrolled([held], e)[0].credentials, e.credentials, "once they've said so");
  }
  for (const [a, b] of [["S", ""], ["", "S"], ["S", "Z"]]) assert.equal(asksFirst(pq(held, a), pq(other, b)), true);
  // As before: the same token, or one side with no key, asks nothing.
  assert.equal(asksFirst(held, sp(A, "a")), false);
  assert.equal(asksFirst(pq(held, "S"), held), false);
  assert.equal(asksFirst(pq(held, "S"), pq(held, "Z")), true);
  for (const none of [undefined, stub(A), { url: A }]) { assert.equal(asksFirst(none, held), false); assert.equal(asksFirst(held, none), false); }
});

test("a bare address never goes over a key", () => {
  const list = [sp(A, "a")];
  assert.equal(withStub(list, stub(A)), list);
  assert.deepEqual(withStub(list, stub(B)), [...list, stub(B)]);
  assert.deepEqual(withStub([{ url: B, starred: true }], stub(B)), [{ ...stub(B), starred: true }]);
});

test("combining accounts: this account's copy wins, unless only the other has the key", () => {
  assert.deepEqual(placed(keyed(sp(A, "mine"), sp(A, "other", { starred: true })), sp(A, "mine")), sp(A, "mine"));
  assert.deepEqual(placed(keyed({ ...stub(A), starred: true }, sp(A, "other")), { starred: true }), sp(A, "other", { starred: true }));
});
