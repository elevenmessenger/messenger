// Tests for the sign-in-a-new-device link codec (homelink.js), run in Node
// (Node 22 has Web Crypto). Same harness style as home/test/crypto.test.mjs.
//   node home/test/homelink.test.mjs
//
// The PINNED VECTOR below is the cross-platform contract: the web mints
// (homelink.js) and the native apps consume (HomeCrypto.swift, HomeLink) —
// ios/.../HomeLinkVectorTests.swift asserts the same T → id/claimSecret/
// claimHash. If either side drifts, fix the implementation, not the vector.
import assert from "node:assert/strict";
import {
  LINK_PREFIX, LINK_PATH,
  randomLinkSecret, buildLinkFragment, parseLinkFragment,
  deriveDeviceLink, sealLinkPayload, openLinkPayload,
} from "../web/static/homelink.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("ok -", name);
  } catch (err) {
    failures++;
    console.error("FAIL -", name);
    console.error(err);
  }
}

// The pinned cross-platform vector (see the header note).
const VECTOR = {
  T: "3q2-7wABAgMEBQYHCAkKCw",
  id: "Rl5H7GVa7lMJJGEJBa_Dcicj2o91NB_1v3iRLJ9RWpc",
  claimSecret: "CwihMd7RAoVw17X67gIQt2J-yOY4_m4D6MPYE9efGrs",
  claimHash: "6357a3edf8ad6b68422cbaf064d386d2e89ae374e2e1192bd421d0ded2f71048",
};

await test("pinned vector: T derives the contract values", async () => {
  const d = await deriveDeviceLink(VECTOR.T);
  assert.equal(d.id, VECTOR.id);
  assert.equal(d.claimSecret, VECTOR.claimSecret);
  assert.equal(d.claimHash, VECTOR.claimHash);
});

await test("payload seals and opens under the derived wrapKey", async () => {
  const d = await deriveDeviceLink(VECTOR.T);
  const payload = { v: 1, dek: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", credId: "cred-fixed" };
  const wrapped = await sealLinkPayload(d.wrapKey, payload);
  assert.deepEqual(await openLinkPayload(d.wrapKey, wrapped), payload);
});

await test("a wrong key never opens the payload", async () => {
  const d = await deriveDeviceLink(VECTOR.T);
  const other = await deriveDeviceLink(randomLinkSecret());
  const wrapped = await sealLinkPayload(d.wrapKey, { v: 1, dek: "x", credId: "" });
  await assert.rejects(() => openLinkPayload(other.wrapKey, wrapped));
});

await test("derivation is deterministic and domain-separated", async () => {
  const a = await deriveDeviceLink(VECTOR.T);
  const b = await deriveDeviceLink(VECTOR.T);
  assert.equal(a.id, b.id);
  assert.equal(a.claimSecret, b.claimSecret);
  assert.notEqual(a.id, a.claimSecret); // different HKDF domains, different bits
  const c = await deriveDeviceLink(randomLinkSecret());
  assert.notEqual(c.id, a.id);
});

await test("fragment codec: build and parse in every pasted shape", () => {
  const T = "3q2-7wABAgMEBQYHCAkKCw";
  const frag = buildLinkFragment(T);
  assert.equal(frag, LINK_PREFIX + T);
  // A whole URL, a bare fragment (with and without #), and whitespace chrome.
  assert.equal(parseLinkFragment(`https://home.example${LINK_PATH}#${frag}`), T);
  assert.equal(parseLinkFragment("#" + frag), T);
  assert.equal(parseLinkFragment(frag), T);
  assert.equal(parseLinkFragment("  " + frag + "  "), T);
});

await test("fragment codec: refuses what isn't a sign-in link", () => {
  assert.equal(parseLinkFragment(""), "");
  assert.equal(parseLinkFragment(null), "");
  assert.equal(parseLinkFragment("https://home.example/link"), "");
  assert.equal(parseLinkFragment("#e1.someInviteSecretHere22"), ""); // an instance invite, not a home link
  assert.equal(parseLinkFragment("h1.too-short"), "");
  assert.equal(parseLinkFragment("h1.has spaces in the secret!!"), "");
});

await test("randomLinkSecret is 16 bytes of b64url", () => {
  const t = randomLinkSecret();
  assert.match(t, /^[A-Za-z0-9_-]{22}$/);
  assert.notEqual(randomLinkSecret(), t);
});

if (failures) {
  console.error(`\n${failures} failing`);
  process.exit(1);
}
console.log("\nhomelink.test.mjs: all passing");
