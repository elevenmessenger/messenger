// 🤖 Tests for phrase sign-in on the web: the crypto core (phrase.js)
// against the shared vectors the Go server and LChatCore also pin
// (home/test/phrase.vectors.json), the strength rule (phrasewords.js), the
// vault edits, the server calls (phraseauth.js) against a fake fetch, and
// the signed-off copy (phrasecopy.js).
//   node home/test/phrase.test.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createPublicKey, verify } from "node:crypto";
import {
  PHRASE_VERSION, PHRASE_ENTRY, PBKDF2_ITERATIONS, normalisePhrase, derivePhrase, phrasePublicKey,
  phraseAuthMessage, signPhraseChallenge, unwrapDEKWithPhrase, wrapDEKForPhrase, hasPhraseEntry,
  withPhraseWrap, withoutPhrase, phraseAddedAt, newAccountTag, accountTagOf, phraseUsername, makePhraseAnswer,
} from "../web/static/phrase.js";
import {
  newPhrase, rerollSlot, typeSlot, insertTyped, addRandomSlot, removeSlot, assemble, strength,
  randomWord, PHRASE_FLOOR_BITS, DEFAULT_WORDS, loadWordList,
} from "../web/static/phrasewords.js";
import WORDS from "../web/static/vendor/eff-large-wordlist.mjs";
import { exportDEK, importDEK, generateDEK, sealBlob, openBlob, unpackBlob } from "../web/static/crypto.js";
import { keyEntryKind, unlockCount } from "../web/static/devicekey.js";
import { phraseLogin, phraseRegister, phraseRemove } from "../web/static/phraseauth.js";
import { PHRASE_COPY, t, PROBLEM_COPY } from "../web/static/phrasecopy.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.stack || e));
    failures++;
  }
}

const vec = JSON.parse(readFileSync(new URL("./phrase.vectors.json", import.meta.url), "utf8"));

await test("vector header names this build's parameters", () => {
  assert.equal(vec.version, PHRASE_VERSION);
  assert.equal(vec.entry, PHRASE_ENTRY);
  assert.equal(vec.kdf.iterations, PBKDF2_ITERATIONS);
  assert.equal(vec.kdf.salt, "eleven-phrase-v1");
  // Eleven's strings, never Keymail's: a Keymail phrase must never collide.
  for (const v of [vec.hkdf.lookup_info, vec.hkdf.auth_info, vec.hkdf.kek_info, vec.sig.message]) {
    assert.ok(/eleven-phrase/.test(v) && !/keymail/.test(v), v);
  }
});

await test("vector: normalisation", () => {
  for (const { input, canonical } of vec.normalise) assert.equal(normalisePhrase(input), canonical, JSON.stringify(input));
});

await test("vector: lookup id, public key and signature, byte for byte", async () => {
  const challenge = new Uint8Array(Buffer.from(vec.sig.challenge_b64u, "base64url"));
  for (const c of vec.cases) {
    assert.equal(normalisePhrase(c.input), c.canonical);
    const d = await derivePhrase(c.canonical);
    assert.equal(d.lookupId, c.lookup_id, c.input);
    assert.equal(await phrasePublicKey(d.authSeed), c.pubkey, c.input);
    assert.equal(await signPhraseChallenge(d.authSeed, vec.sig.purpose, vec.sig.challenge_b64u, vec.sig.rp_id), c.sig, c.input);
    assert.equal(await signPhraseChallenge(d.authSeed, "register", vec.sig.challenge_b64u, vec.sig.rp_id), c.sig_register, c.input);
    // …and an independent Ed25519 (node:crypto) accepts it.
    const spki = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(c.pubkey, "base64url")]);
    const ok = verify(null, phraseAuthMessage(vec.sig.purpose, challenge, vec.sig.rp_id),
      createPublicKey({ key: spki, format: "der", type: "spki" }), Buffer.from(c.sig, "base64url"));
    assert.ok(ok, "node:crypto verifies " + c.input);
    // The keys-map wrap opens to the shared fixture DEK under this phrase's KEK.
    const dek = await unwrapDEKWithPhrase(c.phrase_wrap, d.kek);
    assert.equal(await exportDEK(dek), vec.dek_raw);
  }
});

await test("a different phrase can't open another's wrap", async () => {
  const [a, b] = vec.cases;
  const d = await derivePhrase(b.canonical);
  await assert.rejects(() => unwrapDEKWithPhrase(a.phrase_wrap, d.kek));
});

await test("the signed message binds purpose and host, and refuses bad input", () => {
  const ch = new Uint8Array(32);
  const login = phraseAuthMessage("login", ch, "home.elevenmessenger.com");
  const reg = phraseAuthMessage("register", ch, "home.elevenmessenger.com");
  const other = phraseAuthMessage("login", ch, "evil.example");
  assert.notDeepEqual(login, reg);
  assert.notDeepEqual(login, other);
  assert.throws(() => phraseAuthMessage("reauth", ch, "x"));
  assert.throws(() => phraseAuthMessage("login", new Uint8Array(31), "x"));
});

await test("vector: the strength rule, every boundary", () => {
  assert.equal(vec.strength.floor_bits, PHRASE_FLOOR_BITS);
  for (const c of vec.strength.cases) {
    const r = strength({ slots: c.slots, drawn: c.drawn });
    assert.equal(Math.round(r.bits * 1000) / 1000, c.bits, c.note);
    assert.equal(r.ok, c.ok, c.note);
    assert.deepEqual(r.problems, c.problems, c.note);
  }
});

// 🤖 The list loads on demand; until it has, drawing a word is refused
// rather than falling back to anything weaker.
await test("generator: refuses to draw before the word list loads", async () => {
  assert.throws(() => randomWord(() => 0), /not loaded/);
  assert.throws(() => newPhrase(), /not loaded/);
  const list = await loadWordList();
  assert.equal(list, WORDS);
  assert.equal(await loadWordList(), list, "loads once");
});

await test("generator: seven random words from the EFF list, D/K bookkeeping", () => {
  assert.equal(WORDS.length, 7776);
  assert.equal(new Set(WORDS).size, 7776);
  let st = newPhrase();
  assert.equal(st.slots.length, DEFAULT_WORDS);
  assert.ok(st.slots.every((s) => s.random && WORDS.includes(s.text)));
  assert.ok(strength(st).ok);
  st = rerollSlot(st, 0);
  assert.equal(st.drawn, 8);
  st = typeSlot(st, 1, "herbert");
  assert.equal(st.slots[1].random, false);
  st = insertTyped(st, 2, "in");
  st = addRandomSlot(st);
  assert.equal(st.drawn, 9);
  st = removeSlot(st, st.slots.length - 1);
  assert.equal(st.drawn, 9, "removing a box never refunds a draw");
  assert.equal(assemble({ slots: [{ text: "a" }, { text: "b" }] }), "a-b");
});

await test("generator: rejection sampling has no modulo bias at the edge", () => {
  // A draw at or above the largest multiple of 7776 under 2^32 is thrown away.
  const limit = Math.floor(2 ** 32 / 7776) * 7776;
  const draws = [limit, limit + 5, 2 ** 32 - 1, 7777];
  let i = 0;
  assert.equal(randomWord(() => draws[i++]), WORDS[7777 % 7776]);
  assert.equal(i, 4);
});

await test("vault edits keep every entry and field they don't own", async () => {
  const base = {
    obj: { v: 1, servers: [{ url: "https://x.example" }], futureField: { kept: true } },
    keys: { "cred-abc": "pk-wrap", "device/AAECAwQFBgcICQoLDA0ODw": "dev-wrap", "future/kind": "keep-me" },
  };
  const withP = withPhraseWrap(base, "phrase-wrap", 1790000000000);
  assert.equal(withP.keys[PHRASE_ENTRY], "phrase-wrap");
  assert.equal(withP.keys["future/kind"], "keep-me");
  assert.deepEqual(withP.obj.futureField, { kept: true });
  assert.equal(phraseAddedAt(withP.obj), 1790000000000);
  assert.ok(hasPhraseEntry(withP.keys));
  assert.equal(unlockCount(withP.keys), 4, "a phrase is one more way to unlock");
  // The entry name classifies as "unknown" to the device code — so every
  // existing writer (web and native) already round-trips it untouched.
  assert.equal(keyEntryKind(PHRASE_ENTRY), "unknown");
  const without = withoutPhrase(withP);
  assert.deepEqual(without.keys, base.keys);
  assert.deepEqual(without.obj, base.obj);
  assert.ok(!hasPhraseEntry(without.keys));
  assert.equal(phraseAddedAt(without.obj), 0);
});

await test("#make-phrase never makes over an existing phrase, nor when another way already opens", () => {
  const only = { "device/AAECAwQFBgcICQoLDA0ODw": "w" };
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: only }), "card");
  assert.equal(makePhraseAnswer({ serverHasPhrase: true, keys: only }), "covered", "the server's word wins");
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: { ...only, [PHRASE_ENTRY]: "p" } }), "covered");
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: { ...only, "cred-abc": "k" } }), "covered", "a second way in");
  // More devices aren't cover: any of them may have lost its key already.
  const devices = { ...only, ["device/" + "B".repeat(22)]: "w" };
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: devices }), "card", "two devices, still only devices");
  const withPasskey = { ...devices, "cred-abc": "k" };
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: withPasskey, livePasskeys: ["cred-abc"] }), "covered");
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: withPasskey, livePasskeys: [] }), "card", "that passkey was removed");
  assert.equal(makePhraseAnswer({ serverHasPhrase: false, keys: { ...devices, "newer/kind": "w" } }), "covered", "a newer build's way in");
});

await test("a sealed vault with a phrase wrap opens with the phrase alone", async () => {
  const dek = await generateDEK();
  const d = await derivePhrase(vec.cases[0].canonical);
  const next = withPhraseWrap({ obj: { v: 1, servers: [] }, keys: { "cred-abc": "x" } }, await wrapDEKForPhrase(dek, d.kek), 1);
  const bytes = await sealBlob(next.obj, dek, next.keys);
  const keys = unpackBlob(bytes).keys;
  const again = await derivePhrase(normalisePhrase("  MAPLE orbit gravel tundra pickle sonar velvet "));
  const opened = await openBlob(bytes, await unwrapDEKWithPhrase(keys[PHRASE_ENTRY], again.kek));
  assert.deepEqual(opened.obj, next.obj);
});

// ---- phraseauth.js against a fake home ----------------------------------------

function fakeHome(answers) {
  const calls = [];
  const fetch = async (path, init) => {
    const body = JSON.parse(init.body);
    calls.push({ path, headers: init.headers, body });
    const a = answers(path, body, init.headers);
    return {
      ok: a.status === 200, status: a.status,
      json: async () => a.json,
      text: async () => a.text || JSON.stringify(a.json || {}),
    };
  };
  return { fetch, calls };
}
const CH = Buffer.alloc(32, 7).toString("base64url");
// Each call zeroes the signing seed once used — so every use derives afresh.
const fresh = () => derivePhrase(vec.cases[0].canonical);

await test("phraseLogin: begin → sign → login, nothing secret on the wire", async () => {
  const home = fakeHome((path) => path === "/api/phrase/begin"
    ? { status: 200, json: { session: "S1", challenge: CH } }
    : { status: 200, json: { token: "T", proof: "P", created: false } });
  const derived = await fresh();
  const seed = Buffer.from(derived.authSeed).toString("base64url");
  const res = await phraseLogin(derived, { fetch: home.fetch, rpId: "home.example" });
  assert.deepEqual(res, { token: "T", proof: "P" });
  assert.ok(derived.authSeed.every((b) => b === 0), "the signing seed is zeroed once used");
  assert.equal(home.calls[0].body.purpose, "login");
  assert.equal(home.calls[1].path, "/api/phrase/login?session=S1");
  assert.deepEqual(Object.keys(home.calls[1].body).sort(), ["lookup_id", "sig"]);
  const wire = JSON.stringify(home.calls);
  assert.ok(!wire.includes(vec.cases[0].canonical), "the phrase never leaves");
  assert.ok(!wire.includes(seed), "the signing seed never leaves");
});

await test("phraseLogin: wrong/unknown phrase and the brake map to their codes", async () => {
  for (const [status, text, code] of [
    [401, "That phrase didn't match", "not-matched"],
    [429, "Too many tries", "rate-limited"],
    [500, "db error", "failed"],
  ]) {
    const home = fakeHome((path) => path === "/api/phrase/begin"
      ? { status: 200, json: { session: "S", challenge: CH } } : { status, text });
    await assert.rejects(async () => phraseLogin(await fresh(), { fetch: home.fetch, rpId: "h" }), (e) => e.code === code);
  }
  // A removed-browser answer passes through as itself, not as "failed".
  const removed = Object.assign(new Error("removed"), { removed: true });
  await assert.rejects(async () => phraseLogin(await fresh(), { fetch: async () => { throw removed; }, rpId: "h" }), (e) => e === removed);
});

await test("phraseRegister: token + proof + the vault write ride one request", async () => {
  const home = fakeHome((path) => path === "/api/phrase/begin"
    ? { status: 200, json: { session: "S2", challenge: CH } } : { status: 200, json: { version: "8" } });
  const res = await phraseRegister(await fresh(), { token: "TOK", proof: "PRF", blob: new Uint8Array([1, 2, 3]), ifMatch: "7" },
    { fetch: home.fetch, rpId: "home.example" });
  assert.deepEqual(res, { version: "8" });
  const fin = home.calls[1];
  assert.equal(fin.headers.Authorization, "Bearer TOK");
  assert.equal(fin.headers["X-Ceremony-Proof"], "PRF");
  assert.equal(fin.body.version, PHRASE_VERSION);
  assert.equal(fin.body.if_match, "7");
  assert.equal(fin.body.blob, "AQID");
  assert.equal(fin.body.pubkey, vec.cases[0].pubkey);
  for (const [status, text, code] of [
    [409, "version conflict", "vault-changed"],
    [409, "That phrase is already in use — make a new one", "phrase-taken"],
    [401, "Confirm it's you first", "confirm"],
  ]) {
    const h = fakeHome((path) => path === "/api/phrase/begin"
      ? { status: 200, json: { session: "S", challenge: CH } } : { status, text });
    await assert.rejects(async () => phraseRegister(await fresh(), { token: "T", proof: "P", blob: new Uint8Array(1), ifMatch: "1" },
      { fetch: h.fetch, rpId: "h" }), (e) => e.code === code);
  }
});

await test("phraseRemove: one call, gated the same way", async () => {
  const home = fakeHome(() => ({ status: 200, json: { version: "9" } }));
  const res = await phraseRemove({ token: "TOK", proof: "PRF", blob: new Uint8Array([9]), ifMatch: "8" }, { fetch: home.fetch, rpId: "h" });
  assert.deepEqual(res, { version: "9" });
  assert.equal(home.calls[0].path, "/api/phrase/remove");
  assert.equal(home.calls[0].headers["X-Ceremony-Proof"], "PRF");
  for (const [status, text, code] of [[409, "that's the last way into this account", "last-method"], [404, "no phrase", "no-phrase"]]) {
    const h = fakeHome(() => ({ status, text }));
    await assert.rejects(() => phraseRemove({ token: "T", proof: "P", blob: new Uint8Array(1), ifMatch: "1" }, { fetch: h.fetch, rpId: "h" }), (e) => e.code === code);
  }
});

await test("the password-manager username: per account, random, kept", () => {
  const seen = new Set();
  for (let i = 0; i < 200; i++) {
    const tag = newAccountTag();
    assert.match(tag, /^[ABCDEFGHJKMNPQRSTVWXYZ2-9]{4}$/);
    seen.add(tag);
  }
  assert.ok(seen.size > 190, "random");
  assert.equal(phraseUsername("Eleven account", "K7QX"), "Eleven account · K7QX");
  assert.equal(phraseUsername("Eleven account", ""), "Eleven account");
  const first = withPhraseWrap({ obj: { v: 1 }, keys: {} }, "w", 1, "K7QX");
  assert.equal(accountTagOf(first.obj), "K7QX");
  const again = withPhraseWrap(first, "w2", 2, "ZZZZ");
  assert.equal(accountTagOf(again.obj), "K7QX", "made once, never changed");
  assert.equal(accountTagOf(withoutPhrase(again).obj), "K7QX", "outlives a removed phrase");
  assert.equal(accountTagOf({ accountTag: "<script>" }), "");
});

// ---- the signed-off copy -------------------------------------------------------

await test("copy: Paul's edits and the decided words, exactly", () => {
  assert.equal(t("door.phrase"), "Use a secure phrase");
  assert.equal(t("sealed.phrase"), t("door.phrase"), "one label on every screen");
  assert.equal(t("card.why"), "Eleven doesn't use passwords — they're too easy to guess and too often reused. A few random words are far harder to crack, and easier to remember.");
  assert.equal(t("save.username"), "Eleven account");
  assert.equal(t("manage.title"), "Ways to unlock");
  assert.equal(t("signin.remembered", { device: "browser" }), "Unlocked. This browser will open your spaces from now on.");
  assert.throws(() => t("no.such.id"));
  for (const id of Object.values(PROBLEM_COPY)) assert.ok(PHRASE_COPY[id], id);
});

await test("copy: never 'passkey' or 'backup', and sentence case", () => {
  for (const [id, s] of Object.entries(PHRASE_COPY)) {
    assert.ok(!/passkey|backup/i.test(s), id + ": " + s);
    // Sentence case: no Title Case runs of capitalised words (proper nouns
    // aside — Eleven and the {device} slot).
    const words = s.replace(/Eleven|Ways to unlock|I've|I never|\{\w+\}/g, "").split(/\s+/).slice(1);
    const caps = words.filter((w) => /^[A-Z][a-z]/.test(w));
    assert.ok(caps.length === 0 || /[.!?]/.test(s), id + " looks Title Case: " + s);
  }
});

if (failures) {
  console.log("\n" + failures + " failed");
  process.exit(1);
}
console.log("\nall phrase tests passed");
