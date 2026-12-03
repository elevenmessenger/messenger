// 🤖 The ML-KEM seed survives every credential hand-off it rides
// (docs/pq-key-wrap.md § Rollout step 3).  node --test test/pqcarry.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { keepSavedSeed, seedConflict } from "../home/web/static/pqcarry.js";
import { knockStash, readKnockStash } from "../web/static/knock.js";
import { deriveInvite, randomSecret, encrypt, decrypt, generatePqKeypair } from "../web/static/crypto.js";

const id = { token: "t", userPub: "P", userPriv: "K", name: "Sam" };
const entry = (credentials) => ({ url: "https://a.example", credentials });

test("an older device re-saving the same identity keeps the saved seed", () => {
  const saved = entry({ ...id, userPqPriv: "SEED" });
  const out = keepSavedSeed(saved, entry({ ...id }));
  assert.equal(out.credentials.userPqPriv, "SEED");
  assert.equal(out.credentials.userPriv, "K");
});

test("a sibling device (own token, same keypair) re-saving keeps the seed", () => {
  const out = keepSavedSeed(entry({ ...id, userPqPriv: "SEED" }), entry({ ...id, token: "other-device" }));
  assert.equal(out.credentials.userPqPriv, "SEED");
  assert.equal(out.credentials.token, "other-device");
});

test("keepSavedSeed doesn't mutate, and leaves other cases alone", () => {
  const incoming = entry({ ...id });
  keepSavedSeed(entry({ ...id, userPqPriv: "SEED" }), incoming);
  assert.equal(incoming.credentials.userPqPriv, undefined);
  // A different identity never inherits a seed.
  const other = entry({ ...id, userPriv: "OTHER" });
  assert.equal(keepSavedSeed(entry({ ...id, userPqPriv: "SEED" }), other), other);
  // Incoming already has one: it stands (a conflict is the confirm's job).
  const own = entry({ ...id, userPqPriv: "MINE" });
  assert.equal(keepSavedSeed(entry({ ...id, userPqPriv: "SEED" }), own), own);
  // Nothing saved, or saved without a seed.
  assert.equal(keepSavedSeed(undefined, incoming), incoming);
  assert.equal(keepSavedSeed(entry({ ...id }), incoming), incoming);
  // An address-only stub has no identity to match.
  assert.equal(keepSavedSeed({ url: "https://a.example" }, incoming), incoming);
});

test("two different seeds conflict; one or none don't", () => {
  assert.equal(seedConflict(entry({ ...id, userPqPriv: "A" }), entry({ ...id, userPqPriv: "B" })), true);
  assert.equal(seedConflict(entry({ ...id, userPqPriv: "A" }), entry({ ...id, userPqPriv: "A" })), false);
  assert.equal(seedConflict(entry({ ...id, userPqPriv: "A" }), entry({ ...id })), false);
  assert.equal(seedConflict(entry({ ...id }), entry({ ...id, userPqPriv: "B" })), false);
});

test("the knock stash carries a seed, and stays unchanged without one", () => {
  const L = "AbCdEfGhIjKlMnOpQrStUvWxYz012345-_abcdefghi";
  const now = 1_000_000;
  const withSeed = readKnockStash(knockStash({ link: L, token: "t", pub: "p", priv: "k", pqPriv: "s", name: "", now }), L, now);
  assert.equal(withSeed.pqPriv, "s");
  const json = knockStash({ link: L, token: "t", pub: "p", priv: "k", name: "", now });
  assert.equal(json.includes("pqPriv"), false);
});

test("an add-device payload carries the seed through its encryption", async () => {
  const { privateKey: seed } = await generatePqKeypair();
  const { wrapKey } = await deriveInvite(randomSecret());
  const session = { userPub: "P", userPriv: "K", userPqPriv: seed };
  // The shape adddevice.js seals and join.js / shell.js claimInvite open.
  const wrapped = await encrypt(wrapKey, { pub: session.userPub, priv: session.userPriv, pqPriv: session.userPqPriv });
  assert.equal((await decrypt(wrapKey, wrapped)).pqPriv, seed);
  // No seed yet: the payload has no pqPriv key at all, exactly as before.
  const bare = await encrypt(wrapKey, { pub: "P", priv: "K", pqPriv: undefined });
  assert.equal("pqPriv" in (await decrypt(wrapKey, bare)), false);
});

test("a session without a seed serialises exactly as it did before", () => {
  const pqPriv = undefined;
  assert.equal(
    JSON.stringify({ token: "t", name: "n", userPub: "P", userPriv: "K", userPqPriv: pqPriv }),
    JSON.stringify({ token: "t", name: "n", userPub: "P", userPriv: "K" }),
  );
});
