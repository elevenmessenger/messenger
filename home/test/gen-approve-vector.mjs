// 🤖 Regenerates home/test/approve.vectors.json — the approve-from-device
// wire contract (approvals.js / home/approvals.go): the commitment, the
// 6-digit code, the sealed device name, and the DEK hand-over wrap made FROM
// the approver's committed key. Read by home/test/approvals.test.mjs and by
// LChatCore's ApproveVectorTests.swift, so the native approve/consume
// follow-up is mechanical: implement until both pass.
//
//   node home/test/gen-approve-vector.mjs > home/test/approve.vectors.json
//
// Keys are EXTRACTABLE here only so their private halves can sit in the
// file; real exchanges generate non-extractable one-shot keys. Wrap/label
// bytes differ per run (fresh ivs); only what they open to is asserted.
import { webcrypto as wc } from "node:crypto";
import { bytesToB64url, importDEK } from "../web/static/crypto.js";
import { commitFor, sasFor, sealLabel, wrapForNewDevice } from "../web/static/approvals.js";

const EC = { name: "ECDH", namedCurve: "P-256" };
async function keypair() {
  const kp = await wc.subtle.generateKey(EC, true, ["deriveBits"]);
  return {
    priv: kp.privateKey,
    pub: bytesToB64url(new Uint8Array(await wc.subtle.exportKey("raw", kp.publicKey))),
    pkcs8: bytesToB64url(new Uint8Array(await wc.subtle.exportKey("pkcs8", kp.privateKey))),
  };
}
const n = await keypair();
const a = await keypair();
const nonceN = bytesToB64url(Uint8Array.from({ length: 32 }, (_, i) => i));
const nonceA = bytesToB64url(Uint8Array.from({ length: 32 }, (_, i) => 255 - i));
const dekRaw = "AAcOFRwjKjE4P0ZNVFtiaXB3foWMk5qhqK-2vcTL0tk"; // the home-blob vector's DEK
const label = "Safari on Mac";

console.log(JSON.stringify({
  _about: "🤖 Approve-from-device wire contract. Regenerate: node home/test/gen-approve-vector.mjs. commit = b64url(SHA-256('eleven-approve-commit-v1' || pubN || nonceN)); code = uint32be(SHA-256('eleven-approve-sas-v1' || pubN || nonceN || pubA || nonceA)[0..4]) mod 1e6, zero-padded to 6; label = ECIES(utf8 name -> pubA) (lchat-thread-wrap); wrap = pubA(65) || iv(12) || AES-GCM(HKDF-SHA256(ECDH(privA, pubN), salt '', info 'lchat-thread-wrap'), rawDEK) — the new device MUST check wrap[0..65] == pubA before unwrapping. Byte strings are base64url, keys raw uncompressed P-256 (65 bytes), nonces 32 bytes.",
  digestToCode: [
    { digestHead: "00000000", code: "000000" },
    { digestHead: "000f423f", code: "999999" },
    { digestHead: "000f4240", code: "000000" },
    { digestHead: "ffffffff", code: "967295" },
    { digestHead: "12345678", code: "419896" },
  ],
  fixture: {
    pubN: n.pub, privNPkcs8: n.pkcs8, nonceN,
    pubA: a.pub, privAPkcs8: a.pkcs8, nonceA,
    commit: await commitFor(n.pub, nonceN),
    code: await sasFor(n.pub, nonceN, a.pub, nonceA),
    label,
    sealedLabel: await sealLabel(label, a.pub),
    dekRaw,
    wrap: await wrapForNewDevice(await importDEK(dekRaw), n.pub, { priv: a.priv, pub: a.pub }),
  },
}, null, 2));
