// Tests for the vault lock layer's crypto (web/static/apps/vaultcrypto.js), run
// in Node (Node 22 has Web Crypto).  node test/vaultcrypto.test.mjs
//
// The WebAuthn ceremonies need an authenticator, so — like home's crypto tests —
// PRF outputs here are synthetic 32-byte secrets: kekFromPRF only ever sees the
// bytes, so the pipeline from PRF output to unsealed value is exercised end to
// end, with only the authenticator itself stubbed out.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import {
  prfEvalInput,
  kekFromPRF,
  importKEK,
  generateVaultKeypair,
  wrapVaultPriv,
  unwrapVaultPriv,
  sealValue,
  unsealValue,
  grantVaultKey,
  acceptGrant,
  wrapVaultPrivRecovery,
  unwrapVaultPrivRecovery,
} from "../web/static/apps/vaultcrypto.js";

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

const prf = () => crypto.getRandomValues(new Uint8Array(32));

await test("prfEvalInput is the fixed versioned constant", () => {
  assert.equal(new TextDecoder().decode(prfEvalInput()), "eleven-vault-kek-v1");
});

await test("kekFromPRF is deterministic per PRF output", async () => {
  const out = prf();
  const kek1 = await kekFromPRF(out);
  const kek2 = await kekFromPRF(out);
  const kp = await generateVaultKeypair();
  // Same PRF bytes → interchangeable KEKs (wrap with one, unwrap with the other).
  const wrapped = await wrapVaultPriv(kp.privateKey, kek1);
  assert.equal(await unwrapVaultPriv(wrapped, kek2), kp.privateKey);
});

await test("seal to the vault public key → unseal with the private key (incl. unicode + '=' values)", async () => {
  const kp = await generateVaultKeypair();
  for (const v of ["hunter2", "pässwörd 🌍", "BASE64==", "KEY=VALUE\nOTHER=x", " leading and trailing "]) {
    const sealed = await sealValue(kp.publicKey, v);
    assert.equal(await unsealValue(sealed, kp.privateKey), v);
  }
});

await test("unseal with the wrong private key throws (never a wrong value)", async () => {
  const kp = await generateVaultKeypair();
  const other = await generateVaultKeypair();
  const sealed = await sealValue(kp.publicKey, "secret");
  await assert.rejects(() => unsealValue(sealed, other.privateKey));
});

await test("wrapVaultPriv under one KEK never opens under another", async () => {
  const kp = await generateVaultKeypair();
  const wrapped = await wrapVaultPriv(kp.privateKey, await kekFromPRF(prf()));
  await assert.rejects(async () => unwrapVaultPriv(wrapped, await kekFromPRF(prf())));
});

await test("importKEK: raw 32 bytes (the CLI keychain shape) drive the same wrap format", async () => {
  const kp = await generateVaultKeypair();
  const raw = crypto.getRandomValues(new Uint8Array(32));
  const wrapped = await wrapVaultPriv(kp.privateKey, await importKEK(raw));
  assert.equal(await unwrapVaultPriv(wrapped, await importKEK(raw)), kp.privateKey);
});

await test("the full grant ceremony: lock → request → grant → finish → unseal", async () => {
  // Paul locks: vault keypair, his wrap under his (synthetic) PRF KEK.
  const paulKek = await kekFromPRF(prf());
  const vault = await generateVaultKeypair();
  const paulWrap = await wrapVaultPriv(vault.privateKey, paulKek);
  const sealed = await sealValue(vault.publicKey, "LCHAT_ADMIN_TOKEN=abc123");

  // James requests: his own KEK, an ephemeral keypair, its private half sealed
  // under HIS kek (this is `ephWrapped` riding inside the request event).
  const jamesKek = await kekFromPRF(prf());
  const eph = await generateVaultKeypair();
  const ephWrapped = await wrapVaultPriv(eph.privateKey, jamesKek);

  // Paul approves: unlock (his kek → vault priv), wrap the vault key to the
  // request's ephemeral public key (this is `granted` in vault.grant).
  const paulPriv = await unwrapVaultPriv(paulWrap, paulKek);
  const granted = await grantVaultKey(paulPriv, eph.publicKey);

  // James finishes: his kek opens ephWrapped, the ephemeral key opens the
  // grant, and his own durable wrap goes into the keyring.
  const ephPriv = await unwrapVaultPriv(ephWrapped, jamesKek);
  const jamesPriv = await acceptGrant(granted, ephPriv);
  const jamesWrap = await wrapVaultPriv(jamesPriv, jamesKek);

  // Both members now unseal the same value through their own biometric-gated wrap.
  assert.equal(await unsealValue(sealed, await unwrapVaultPriv(paulWrap, paulKek)), "LCHAT_ADMIN_TOKEN=abc123");
  assert.equal(await unsealValue(sealed, await unwrapVaultPriv(jamesWrap, jamesKek)), "LCHAT_ADMIN_TOKEN=abc123");
  // …and a third party holding only the grant (no ephemeral key) gets nothing.
  const stranger = await generateVaultKeypair();
  await assert.rejects(() => acceptGrant(granted, stranger.privateKey));
});

// ---- 🤖 the recovery wrap (#995) — passphrase break-glass ---------------------

await test("recovery wrap: passphrase round-trip (incl. unicode passphrase)", async () => {
  const kp = await generateVaultKeypair();
  for (const pass of ["a-strong-1password-passphrase", "pä55phräse with spaces 🔑", "x".repeat(200)]) {
    const wrapped = await wrapVaultPrivRecovery(kp.privateKey, pass);
    assert.equal(await unwrapVaultPrivRecovery(wrapped, pass), kp.privateKey);
  }
});

await test("recovery wrap: a wrong passphrase throws (never a wrong-but-accepted key)", async () => {
  const kp = await generateVaultKeypair();
  const wrapped = await wrapVaultPrivRecovery(kp.privateKey, "the-right-passphrase-here");
  await assert.rejects(async () => unwrapVaultPrivRecovery(wrapped, "the-wrong-passphrase"));
});

await test("recovery wrap: fresh salt each time (two wraps of the same key differ)", async () => {
  const kp = await generateVaultKeypair();
  const a = await wrapVaultPrivRecovery(kp.privateKey, "same-passphrase-both");
  const b = await wrapVaultPrivRecovery(kp.privateKey, "same-passphrase-both");
  assert.notEqual(a, b); // random salt+iv — no deterministic ciphertext
});

await test("recovery wrap: cross-impl vector — JS opens BOTH the JS- and Go-minted blobs", async () => {
  // The same file eleven/recovery_test.go reads; opening the Go-minted blob is
  // the Go→JS direction of the pin (JS→Go is asserted on the Go side).
  const v = JSON.parse(readFileSync(join(dirname(fileURLToPath(import.meta.url)), "recovery-vector.json"), "utf8"));
  assert.equal(await unwrapVaultPrivRecovery(v.jsWrapped, v.passphrase), v.privateKey, "JS opens its own blob");
  assert.notEqual(v.goWrapped, "PLACEHOLDER_FILLED_BY_GO_TEST", "goWrapped must be filled from the Go test");
  assert.equal(await unwrapVaultPrivRecovery(v.goWrapped, v.passphrase), v.privateKey, "JS opens the Go-minted blob (Go→JS)");
});

console.log(failures === 0 ? "\nALL PASSED" : `\n${failures} FAILED`);
process.exit(failures === 0 ? 0 : 1);
