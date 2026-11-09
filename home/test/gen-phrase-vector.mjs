// 🤖 Regenerates home/test/phrase.vectors.json — the cross-language pin for
// phrase sign-in (home/web/static/phrase.js + phrasewords.js). Everything in
// the derivation is deterministic (PBKDF2, HKDF, Ed25519), so the Go server
// (home/phrase_test.go) and LChatCore (PhraseVectorTests.swift) must
// reproduce every derived field EXACTLY (an Ed25519 signer that randomises
// may instead VERIFY the listed sigs and its own):
//
//   canonical = normalise(input)
//   seed      = PBKDF2-HMAC-SHA256(canonical, "eleven-phrase-v1", 600000, 32)
//   lookup_id = b64url(HKDF-SHA256(seed, salt "", info "eleven-phrase-lookup", 32))
//   auth_seed = HKDF-SHA256(seed, "", "eleven-phrase-auth", 32)  (Ed25519 seed)
//   pubkey    = b64url(Ed25519 public key of auth_seed)
//   sig       = b64url(Ed25519(auth_seed, message)), message =
//               "eleven-phrase-auth-v1" 00 purpose 00 challenge(32 raw) rp_id
//               (sig for "login", sig_register for "register")
//   kek       = HKDF-SHA256(seed, "", "eleven-phrase-kek", 32) — AES-GCM-256
//
//   node home/test/gen-phrase-vector.mjs > home/test/phrase.vectors.json
//
// Every derived value is self-checked against node:crypto (an independent
// implementation) before anything prints. The KEK is listed (kek_check — a
// hash, not the key) and exercised the way a native port really uses it: the
// fixture's "phrase/v1" wrap must open to the shared fixture DEK (the same
// DEK as vault-keys.vectors.json). That wrap's bytes differ per run (fresh
// IV); only what it opens to is asserted, so regenerating is safe.
import { pbkdf2Sync, hkdfSync, createPrivateKey, createPublicKey, sign, verify, createHash } from "node:crypto";
import {
  PHRASE_VERSION, PHRASE_ENTRY, PBKDF2_ITERATIONS, normalisePhrase, derivePhrase,
  phrasePublicKey, signPhraseChallenge, wrapDEKForPhrase,
} from "../web/static/phrase.js";
import { importDEK } from "../web/static/crypto.js";
import { strength, PHRASE_FLOOR_BITS, WORD_BITS, MIN_WORD_LEN } from "../web/static/phrasewords.js";

const PURPOSE = "login";
const RP_ID = "home.elevenmessenger.com";
const challenge = new Uint8Array(32).map((_, i) => i); // 0x00..0x1f
const challengeB64u = Buffer.from(challenge).toString("base64url");
const DEK_RAW = "AAcOFRwjKjE4P0ZNVFtiaXB3foWMk5qhqK-2vcTL0tk"; // vault-keys.vectors.json's

const fail = (what) => { console.error("FAIL: " + what); process.exit(1); };

// Normalisation-only cases: what the field must accept as the same phrase.
const normalise = [
  ["maple-orbit-gravel-tundra-pickle-sonar-velvet", "maple-orbit-gravel-tundra-pickle-sonar-velvet"],
  ["Maple Orbit  gravel-Tundra", "maple-orbit-gravel-tundra"],
  ["  harbor--quartz lantern\tmosaic\nfalcon  ", "harbor-quartz-lantern-mosaic-falcon"],
  ["- leading and trailing -", "leading-and-trailing"],
  ["t-shirt yo-yo", "t-shirt-yo-yo"],
  ["ＦＵＬＬ　ＷＩＤＴＨ", "full-width"], // NFKC folds full-width letters and the ideographic space
  ["Straße CAFÉ", "straße-café"],
  // JavaScript's toLowerCase applies Greek final sigma (Σ → ς at a word's
  // end, σ elsewhere); every implementation must match it.
  ["ΟΔΟΣ ΣΟΦΟΣ Σ", "οδος-σοφος-σ"],
  ["ΟΔΟΣ-ΣΟΦΟΣ", "οδος-σοφος"],
  ["", ""],
];
for (const [input, want] of normalise) {
  if (normalisePhrase(input) !== want) fail("normalise " + JSON.stringify(input));
}

const inputs = [
  "maple-orbit-gravel-tundra-pickle-sonar-velvet", // already canonical
  "Falcon ember WILLOW-quartz lantern  Mosaic harbor", // typed by hand
  "  harbor--quartz lantern\tmosaic\nfalcon ember-willow  ", // odd spacing
];

const messageFor = (purpose) => Buffer.concat([
  Buffer.from("eleven-phrase-auth-v1"), Buffer.from([0]), Buffer.from(purpose), Buffer.from([0]),
  Buffer.from(challenge), Buffer.from(RP_ID),
]);
const message = messageFor(PURPOSE);

const cases = [];
for (const input of inputs) {
  const canonical = normalisePhrase(input);
  const d = await derivePhrase(canonical);
  const pubkey = await phrasePublicKey(d.authSeed);
  const sig = await signPhraseChallenge(d.authSeed, PURPOSE, challengeB64u, RP_ID);
  const sigRegister = await signPhraseChallenge(d.authSeed, "register", challengeB64u, RP_ID);

  const seed = pbkdf2Sync(canonical, PHRASE_VERSION, PBKDF2_ITERATIONS, 32, "sha256");
  const hk = (info) => new Uint8Array(hkdfSync("sha256", seed, "", info, 32));
  const auth = hk("eleven-phrase-auth");
  const priv = createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(auth)]), format: "der", type: "pkcs8" });
  const spki = createPublicKey(priv).export({ format: "der", type: "spki" });
  if (d.lookupId !== Buffer.from(hk("eleven-phrase-lookup")).toString("base64url")) fail("lookup_id " + input);
  if (Buffer.compare(Buffer.from(d.authSeed), Buffer.from(auth)) !== 0) fail("auth_seed " + input);
  if (pubkey !== spki.subarray(-32).toString("base64url")) fail("pubkey " + input);
  if (sig !== sign(null, message, priv).toString("base64url")) fail("sig " + input);
  if (!verify(null, message, createPublicKey(priv), Buffer.from(sig, "base64url"))) fail("verify " + input);
  if (sigRegister !== sign(null, messageFor("register"), priv).toString("base64url")) fail("sig_register " + input);
  if (sigRegister === sig) fail("purpose not bound " + input);

  const kekRaw = hk("eleven-phrase-kek");
  const kekCheck = createHash("sha256").update("eleven-phrase-kek-check").update(kekRaw).digest().subarray(0, 16).toString("base64url");
  const wrap = await wrapDEKForPhrase(await importDEK(DEK_RAW), d.kek);
  cases.push({ input, canonical, lookup_id: d.lookupId, pubkey, sig, sig_register: sigRegister, kek_check: kekCheck, phrase_wrap: wrap });
}

// The strength rule (phrasewords.js strength): typed words earn nothing,
// random ones earn 12.925 bits less log2 C(drawn, kept). Natives draw the
// same card, so they must agree on every boundary.
const R = (text = "abacus") => ({ text, random: true });
const T = (text) => ({ text, random: false });
const st = (slots, drawn) => ({ slots, drawn });
const strengthCases = [
  ["fresh seven", st([R(), R(), R(), R(), R(), R(), R()], 7)],
  ["one typed over (six of seven) — exactly the floor", st([T("herbert"), R(), R(), R(), R(), R(), R()], 7)],
  ["two typed over", st([T("herbert"), T("park"), R(), R(), R(), R(), R()], 7)],
  ["two typed, one added", st([T("herbert"), T("park"), R(), R(), R(), R(), R(), R()], 8)],
  ["one reroll", st([R(), R(), R(), R(), R(), R(), R()], 8)],
  ["typed words inserted", st([R(), T("in"), T("the"), R(), R(), R(), R(), R(), R()], 7)],
  ["empty box", st([R(), R(), R(), R(), R(), R(), T("")], 7)],
  ["short word", st([R(), R(), R(), R(), R(), R(), R(), T("ab")], 7)],
  ["dashes are not letters", st([R(), R(), R(), R(), R(), R(), R(), T("a-b")], 7)],
  ["five random only", st([R(), R(), R(), R(), R()], 5)],
];
const strengthOut = strengthCases.map(([note, s]) => {
  const r = strength(s);
  return { note, slots: s.slots, drawn: s.drawn, bits: Math.round(r.bits * 1000) / 1000, ok: r.ok, problems: r.problems };
});

console.log(JSON.stringify({
  _about: "🤖 Phrase sign-in contract (home/web/static/phrase.js, phrasewords.js). Regenerate: node home/test/gen-phrase-vector.mjs > home/test/phrase.vectors.json. Pinned by home/test/phrase.test.mjs and home/phrase_test.go (and the native apps' own vector test). phrase_wrap bytes differ per run (fresh IV); only what they open to is asserted.",
  version: PHRASE_VERSION,
  entry: PHRASE_ENTRY,
  normalisation: "NFKC, lowercase, every run of whitespace and/or '-' becomes one '-', none at either end",
  normalise: normalise.map(([input, canonical]) => ({ input, canonical })),
  kdf: { pbkdf2: "HMAC-SHA256", salt: PHRASE_VERSION, iterations: PBKDF2_ITERATIONS, dklen: 32 },
  hkdf: { hash: "SHA-256", salt: "", lookup_info: "eleven-phrase-lookup", auth_info: "eleven-phrase-auth", kek_info: "eleven-phrase-kek", length: 32 },
  kek_check: "first 16 bytes of SHA-256(\"eleven-phrase-kek-check\" ‖ raw KEK), base64url — a test-only fingerprint; the KEK itself never leaves a client",
  sig: {
    algorithm: "Ed25519 (RFC 8032)",
    message: "\"eleven-phrase-auth-v1\" 0x00 purpose 0x00 challenge(32 raw bytes) rp_id(UTF-8)",
    purposes: ["register", "login"],
    purpose: PURPOSE,
    rp_id: RP_ID,
    challenge_b64u: challengeB64u,
  },
  dek_raw: DEK_RAW,
  cases,
  strength: {
    floor_bits: PHRASE_FLOOR_BITS,
    word_bits: Math.round(WORD_BITS * 1e6) / 1e6,
    min_word_len: MIN_WORD_LEN,
    rule: "bits = word_bits·K − log2 C(D, K); K = random slots kept, D = max(drawn, K); typed slots earn 0. Problems, in order: too-weak (bits < floor), empty-slot, short-word (< min_word_len Unicode letters/digits in the slot's normalised text).",
    cases: strengthOut,
  },
}, null, 2));
