# 🤖 Post-quantum hybrid key wrap

Status: **step 1 built** — readers and writers exist on web, Go and native
(Swift, with the apps' minimum raised to iOS 26 / macOS 26); nothing writes
hybrid blobs yet. Step 3 waits until a native build with the reader is minted
and installed.

## Why

Every key that protects member content reaches its holders through one
primitive: ECIES to a member's long-lived **P-256** public key
(`wrapThreadKey` / `sealForPub` in `web/static/crypto.js`). Thread keys, the
instance key, tier keys and capability grants are all stored on the server
wrapped that way. AES-256-GCM, SHA-256, HKDF, HMAC and PBKDF2 carry the rest,
and none of those is in question.

In late November 2026 the NSA said AI labs had privately disclosed findings
affecting "some existing cryptographic systems" and told its most sensitive
networks to accelerate the move to post-quantum cryptography, without naming
the systems. Some cryptographers read that as pointing at 256-bit elliptic
curves; nothing public confirms it. The one published result (Anthropic's
lattice paper) is a theoretical, far-from-practical speed-up against ML-KEM /
ML-DSA at very large parameters.

If P-256 falls, the "server compromised → attacker gets nothing" rule falls
with it: a copy of the database holds every wrapped key, and the roster holds
every public key. And a copy taken **today** is decryptable **later**. So the
fix has to land before the break, not after it.

## The construction

A hybrid wrap needs **both** an elliptic-curve and a lattice problem broken.
Neither alone opens it — which matters because the lattice side is also under
(theoretical) pressure.

```
blob = 0x02 || ephPub(65) || kemCt(1568) || iv(12) || ciphertext+tag

key  = HKDF-SHA256(ikm  = kemSecret(32) || ecdhSecret(32) || ephPub(65) || recipientEcPub(65),
                   salt = "", info = "lchat-hybrid-wrap-v2")
AAD  = the 1634-byte header (0x02 || ephPub || kemCt)
```

- **ML-KEM-1024** (FIPS 203). Private key = the 64-byte seed `d || z`, the form
  Go `crypto/mlkem`, noble (web) and CryptoKit all accept, so one base64url
  string moves between platforms. Public key = 1568-byte encapsulation key.
- **Why 1024, not 768** (Paul, 2026-12-03). The NSA advisory may mean
  256-bit curves are weak *classically*, now. If so, the P-256 half adds
  little and ML-KEM carries the wrap on its own, so it gets the largest
  parameter set (CNSA 2.0's). The cost is about 500 bytes per wrap. The
  first shape, `0x01` over ML-KEM-768, shipped only as a reader and was
  never written; it is retired and its byte is never reused.
- **The version byte is the migration.** A classic blob always begins `0x04`
  (an uncompressed P-256 point). Readers dispatch on byte 0; no column, flag or
  schema change says which shape a stored blob is. A future format takes a new
  byte (`0x03`…), never an edit to v2.
- **Binding.** `ephPub` and the recipient's own point go into the KDF and the
  header is the GCM AAD. The classic shape binds neither, so negating the
  ephemeral point's Y yields a second blob that opens identically (harmless
  for key wraps, but not carried forward; `test/pqwrap.test.mjs` pins that the
  hybrid shape rejects it). Rastrillo's envelope has the same property (its
  #419).
- Blob size: 1,694 bytes for a 32-byte thread key, versus 109 classic. One per
  member per thread; fine.

## Where it lives

| Platform | Code | Notes |
|---|---|---|
| Web | `web/static/crypto.js` § post-quantum hybrid wrap | ML-KEM from `web/static/vendor/mlkem.js` (noble-post-quantum, vendored, lazy-loaded) |
| Go (bots, sidecars) | `internal/e2ee/hybrid.go` | stdlib `crypto/mlkem` |
| Node agent | imports `web/static/crypto.js` | gets it for free |
| iOS / Mac | `ios/LChatCore/Sources/LChatCore/PQWrap.swift` | CryptoKit `MLKEM1024`; `ECIES.unwrap`/`open` dispatch on byte 0 |

Contract: `internal/e2ee/testdata/pq-vectors.json`, generated from crypto.js
by `test/gen-pq-vectors.mjs`, opened by `test/pqwrap.test.mjs`,
`internal/e2ee/hybrid_test.go` and `PQWrapVectorTests.swift`. Kept separate from
`vectors.json` so it can move into a shared crypto testdata set later.

API shape: the classic openers take an optional ML-KEM private key
(`unwrapThreadKey(wrapped, priv, pqPriv)`, `openSealed(sealed, priv, pqPriv)`;
Go `UnwrapThreadKeyPQ` / `OpenSealedPQ`). Callers can pass it unconditionally;
a classic blob ignores it, a hybrid blob without it fails with a named error
("no post-quantum key on this device" / `ErrNoPQKey`). Writers are separate
functions (`wrapThreadKeyHybrid`, `sealForPubHybrid`).

## Rollout (non-breaking)

Every step ships on its own and changes nothing for a member who hasn't
reached it.

1. **Readers everywhere** — web, Go and Swift done. No client writes hybrid
   blobs yet, so this is invisible. Native must be minted *and installed*
   before step 3.
2. **Keys.** Each member gets an ML-KEM keypair; the public key is published in
   a new nullable `users.pq_public_key` (additive) and journalled in key
   transparency as its own event kind (`bind_mac` is write-once). The private
   key is stored beside the P-256 key on each device and rides add-device
   links (the fragment channel is symmetric, so already PQ-safe).
3. **Writers.** Wrap hybrid to any recipient with a published ML-KEM key;
   classic to anyone without. Applies to thread keys, the instance key, tier
   keys and `sealForPub` grants.
4. **Re-wrap.** Each member re-wraps the keys they hold to themselves, via the
   existing reconcile path. Server replaces their row.
5. **Purge.** Delete remaining classic wraps for members whose devices all hold
   the ML-KEM key. Only from here does a *new* copy of the database stop being
   P-256-only.

## Hard parts (decide before step 2)

- **A member's other existing devices.** The device that mints the ML-KEM key
  has no PQ-safe channel to a sibling device it already shares an identity
  with: approve-from-device (`HomeApproval`) is itself P-256 ECDH. Options:
  (a) ship it through the passkey-protected home backup (symmetric, PQ-safe),
  or (b) give each device its own ML-KEM key and wrap per device. Step 5 waits
  until every active device of that member holds one. Deterministically
  deriving the ML-KEM seed from the P-256 private key is **not** an option: it
  falls exactly when P-256 does.
- **Approve-from-device and the home vault** use P-256 ECDH to hand over the
  vault DEK. They need the same hybrid treatment, or the vault (which holds the
  identity keys, ML-KEM included) becomes the soft path.
- **Copies taken before the purge** — database snapshots, Litestream S3
  generations, `/data/trash` archives — keep the classic wraps. History under
  an unrotated thread key stays exposed to whoever already holds such a copy.
  Real protection for future messages needs thread-key rotation (a new epoch
  key), which is currently deferred (`db.go`: "rekey-on-leave is deferred").
  Backup retention should be bounded so old copies age out.

## Decided: native ML-KEM via CryptoKit, minimum OS 26

CryptoKit's `MLKEM1024` needs iOS 26 / macOS 26. Rather than carry a second
Swift ML-KEM for older systems, the apps' minimum was raised from iOS 17 /
macOS 14 to 26 (Paul, 2026-12-03). Members on older systems stop receiving
app updates from the release that carries it.

## Not in scope here

- Signatures (key-transparency checkpoints, release signing). A future break
  matters for those only at forgery time, not retroactively, so they follow
  later.
- TLS. It's a separate layer and only ever carries ciphertext; the edges'
  post-quantum key exchange is its own question.
