// 🤖 Regenerates home/test/vault-keys.vectors.json — the cross-implementation
// pin for the vault's keys-map entries (devicekey.js): how names classify,
// the device-wrap format (the lchat-thread-wrap ECIES of the raw DEK), the
// DEK check value, and a whole envelope whose header mixes a passkey wrap, a
// device wrap and an entry from a "future" build, with an encrypted object
// carrying fields a reader may not know. Both suites read the SAME file:
//   web:    home/test/devicekey.test.mjs
//   native: ios/LChatCore/Tests/LChatCoreTests/VaultKeysVectorTests.swift
// The native test's job is the forward-compat rule: a native writer must
// round-trip every keys-map entry and every object field it doesn't own.
//
//   node home/test/gen-vault-keys-vector.mjs > home/test/vault-keys.vectors.json
//
// The envelope/wrap bytes differ per run (fresh ECIES ephemeral + AES-GCM
// ivs); only what they OPEN to is asserted, so regenerating is safe.
import { webcrypto as wc } from "node:crypto";
import { importDEK, sealBlob, bytesToB64url } from "../web/static/crypto.js";
import { wrapDEKForDevice, dekCheck } from "../web/static/devicekey.js";

// The same fixed DEK + passkey wrap the home-blob vector uses
// (HomeCryptoTests.swift) — so this file composes with that one.
const dekRaw = "AAcOFRwjKjE4P0ZNVFtiaXB3foWMk5qhqK-2vcTL0tk";
const credId = "cred-abc";
const passkeyWrap = "LfDy9OjW1vWNWfVcpShcxANG7mcWIpsrDtS2yrlhic7KwdN1abiQIF8zOg7EdHF5p9oaI0f09LGg_Wvl";
const deviceId = "AAECAwQFBgcICQoLDA0ODw"; // 16 bytes 0..15, base64url

// The fixture device key is EXTRACTABLE only so its private half can sit in
// this file for the other implementations — a real device key never is.
const kp = await wc.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
const devicePub = bytesToB64url(new Uint8Array(await wc.subtle.exportKey("raw", kp.publicKey)));
const devicePrivPkcs8 = bytesToB64url(new Uint8Array(await wc.subtle.exportKey("pkcs8", kp.privateKey)));

const dek = await importDEK(dekRaw);
const deviceWrap = await wrapDEKForDevice(dek, devicePub);
const keys = {
  [credId]: passkeyWrap,
  ["device/" + deviceId]: deviceWrap,
  "future/kind": "an-entry-a-newer-build-wrote-readers-must-keep-it",
};
const obj = {
  v: 1,
  servers: [{ url: "https://test.example.com", name: "Test" }],
  devices: { [deviceId]: { label: "Safari on Mac", pub: devicePub, added: 1790000000000 } },
  futureField: { kept: true },
};
const envelope = bytesToB64url(await sealBlob(obj, dek, keys));

console.log(JSON.stringify({
  _about: "🤖 The vault keys-map contract (devicekey.js). Regenerate: node home/test/gen-vault-keys-vector.mjs. Rules: readers skip entries they can't use; writers round-trip every entry and object field they don't own; 'device/<22-char base64url id>' is a device wrap = base64url(ephPub(65)||iv(12)||AES-GCM(HKDF-SHA256(ECDH, salt='', info='lchat-thread-wrap'), rawDEK)).",
  prefix: "device/",
  classify: [
    { name: "device/" + deviceId, kind: "device", id: deviceId },
    { name: credId, kind: "passkey" },
    { name: "Xk3v_Qa-9LmN0pRs7TuVwX", kind: "passkey" },
    { name: "device/too-short", kind: "unknown" },
    { name: "device/" + deviceId + "x", kind: "unknown" },
    { name: "future/kind", kind: "unknown" },
    { name: "", kind: "unknown" },
  ],
  fixture: {
    dekRaw,
    dekCheck: await dekCheck(dek),
    credId,
    passkeyWrap,
    deviceId,
    devicePub,
    devicePrivPkcs8,
    deviceWrap,
    keys,
    obj,
    envelope,
  },
}, null, 2));
