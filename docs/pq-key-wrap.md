# 🤖 Post-quantum hybrid key wrap

Status: **step 1 shipped** (#1726, #1727): readers and writers on web, Go
and native (Swift, with the apps' minimum raised to iOS 26 / macOS 26),
moved to ML-KEM-1024 before any blob was written (#1748). **Step 2: server
side built** (`internal/messenger/pqkeys.go`, #1733). **Step 3: web and Go carry the seed**
(#1739), and native does too (#1752). Nothing mints a seed or writes a
hybrid blob yet.
The rollout was revised twice on 2026-12-03 after independent reviews (Fable
5.2 and GPT-6-Astra), the second time in light of the NSA advisory.

**The format below is interim and will never be written.** Paul decided on
2026-12-03 that Eleven converges on rastrillo's crypto v2 sealing, so that
every app shares one method. Rastrillo's spec is
`docs/superpowers/specs/2026-12-04-crypto-v2-design.md` on rastrillo main.
That method is standard HPKE base mode with MLKEM1024-P384, HKDF-SHA256 and
AES-256-GCM. A sealed blob is `02 01 ‖ enc(1665) ‖ ct`, and a box key is a
32-byte seed of its own, not tied to the member's P-256 key. Go has it in
`internal/e2ee/v2.go`, and native in LChatCore's `PQSealV2.swift`. Both are
pinned to rastrillo's golden vectors, and neither is called yet. Rastrillo
has no Swift twin, so that one is ours. It builds the suite from CryptoKit's
ML-KEM-1024, P-384, SHA3-256 and HMAC, plus a small `SHAKE256.swift`. It
makes FIPS 203's public-key modulus check itself, because CryptoKit doesn't.
The readers and writers switch to it on web, Go and native together, once
the web twin (rastrillo's `crypto-v2.mjs`) exists. The server key check and
this document change in the same PR.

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

Every step ships on its own and changes nothing for a device that hasn't
reached it. The organising fact (second review round, 2026-12-03): **only a
content key that never had a classic wrap is protected.** Re-wrapping an
existing key protects nothing already copied, so fresh keys come straight
after the seed is established, and re-wrapping history is clean-up.

1. **Readers everywhere** — shipped (#1726, #1727, #1748). Native must be
   minted *and installed* before anything writes hybrid blobs.
2. **Server: one ML-KEM public key per member** (`internal/messenger/pqkeys.go`, #1733). Stored
   in its own table, `user_pq_keys`, published with
   `POST /api/pqkey {token, pq_public_key}` and read with `GET /api/pqkeys`
   → `{keys: {user_id: key}}`, scoped to exactly the people the caller's
   roster shows (connections plus self; all members for a vetted bot). A
   separate table and endpoint so the roster wire format natives decode stays
   untouched, and so `internal/messenger/db.go`/`internal/messenger/server.go` don't grow. Set once like the P-256
   key (same key again is a no-op, a different one is a 409; a P-256 key must
   exist first); the first publish is journalled as a `pqkey`
   key-transparency event.
3. **Carry the seed everywhere a P-256 private key goes** — web session,
   knock stash, add-device payload, vault credentials, restore, Swift
   `SavedInstance`, Go `Session` (also the Node sidecar's format) — as an
   optional field, with round-trip tests proving no path drops it, and an
   older copy never overwriting a newer seed (#1739 for web and Go). Then
   "fill in": a device that already has a space takes a missing seed from the
   vault, accepting it only if it derives the published public key. Nothing
   generates a seed yet.
4. **Hybrid hand-overs.** Approve-from-device, the Mac/CLI browser sign-in
   handoff and the web restore round trip all hand over secrets with a
   P-256-only exchange today. They gain an ephemeral ML-KEM half (all three
   are interactive, so fresh keys per exchange), version-negotiated, with the
   ML-KEM material bound into the approval commitment and confirmation code.
5. **Fresh vault DEK and fresh device keys, together.** A hand-over recorded
   in the past exposes today's DEK. That DEK opens today's vault, and the vault
   holds every device's public key, so a new DEK wrapped to those *same*
   P-256 device keys falls to the same attacker. So each vault re-seals once
   under a new DEK, with every device minting a new device key (hybrid where
   the vault's 24 KiB upload ceiling allows, `home/main.go`) and the old
   device wraps dropped. The new DEK is wrapped through the real secrets
   (passkey PRF, phrase, the new device keys), never derived from or bridged
   through the old one.
6. **Establish the seed.** Mint, write it to the vault, confirm, *then*
   publish. On a 409, take the winner's seed from the vault (or an add-device
   link for members without a vault). The server first gains a lost-seed
   escape: replacement allowed while no hybrid wrap to that member exists.
   A device that meets a hybrid blob without the seed (`ErrNoPQKey` / "no
   post-quantum key on this device") fills it in from the vault, so
   per-device readiness tracking is needed only for members without a
   vault, whose devices can't fill in.
7. **Fresh content keys, hybrid only.** New threads, and new epochs of
   existing thread, instance and tier keys, are wrapped hybrid-only once every
   member they go to has published an ML-KEM key; until then that thread stays
   classic. Old epochs stay readable for history. These are fresh inserts, so
   no replace-my-wrap operation is needed. A device on an app too old to open
   them is asked to update.
8. **Re-wrap old epochs, then purge their classic wraps.** This protects
   history only against copies not yet taken, so it's clean-up, not a gate.
   It does need an explicit, authorized replace-my-wrap operation: today
   thread-member and instance-grant inserts are `DO NOTHING`.

## Hard parts and what the reviews corrected

- **Sibling devices get the seed through the home vault** (Paul,
  2026-12-03), with a single ML-KEM key per member. Per-device keys were
  rejected: more server state, more wraps, and a member who loses every
  device can't open solo threads. Deriving the seed from the P-256 key is
  never an option — it falls exactly when P-256 does.
- **The vault's device keys are the soft path after all.** A stolen vault
  blob alone lacks the device public keys (they live inside it,
  `home/web/static/devicekey.js`), but one recorded hand-over supplies the
  old DEK, the old DEK opens the vault, and then every P-256 device wrap is
  open to a curve break. Hence step 5 rotates device keys with the DEK
  (GPT-6-Astra's correction).
- **Recorded hand-overs are the live exposure**: the approval relay keeps
  exchanges in memory only, but someone recording the live home server
  process could keep them. Hence steps 4 and 5.
- **The vault is optional**, so it can't be the only channel: members
  without one get the seed through add-device links.
- **Mixed versions.** A stale client can recreate a classic path, overwrite
  credentials without the seed, or strand a published key. Every step above
  is gated so devices that haven't upgraded keep working on the classic
  path, and nothing is purged until they have upgraded or been retired.
- **The recovery phrase** is symmetric (PBKDF2) but has about 75 bits of
  entropy; its post-quantum strength is a separate decision.
- **Copies taken before the purge** — database snapshots, Litestream S3
  generations, `/data/trash` archives — keep the classic wraps. Backup
  retention should be bounded so old copies age out.
- **Rastrillo** (the shared crypto library) adopts this exact format with
  its caller's context string as the HKDF info; Eleven's context is
  `lchat-hybrid-wrap-v2`, so the two stay byte-compatible.

## Decided: native ML-KEM via CryptoKit, minimum OS 26

CryptoKit's `MLKEM1024` needs iOS 26 / macOS 26. Rather than carry a second
Swift ML-KEM for older systems, the apps' minimum was raised from iOS 17 /
macOS 14 to 26 (Paul, 2026-12-03). Members on older systems stop receiving
app updates from the release that carries it.

## Signatures and transport: possibly live now, tracked separately

The earlier version of this doc deferred these because a signature break
matters "only at forgery time". If the advisory means 256-bit curves are
weak *classically*, forgery time may be now. In order of urgency:

- **TLS certificate keys.** The router's wildcard certificates use ECDSA
  P-256 keys (`internal/certs/wildcard.go`). A forged certificate serves
  malicious JavaScript, which is total loss for web clients. Move the leaf
  keys to RSA-3072; the rest of the web PKI is outside our control.
- **TLS key exchange.** TLS does not "only carry ciphertext", as this doc
  used to say: it carries the wraps, the public keys and the app's
  JavaScript, so a recorder plus a curve break equals a database copy.
  Confirm hybrid X25519MLKEM768 on every edge, Carloku included.
- **Server release signing.** Ed25519 (`internal/release`) guards the fleet's
  hourly auto-update. Dual-sign with ML-DSA and require both.
- **Tunnel claims** (`internal/tunnel/claims.go`, Ed25519): forgery steals
  a relay hostname, which is an origin. **Phrase sign-in** (`home/phrase.go`,
  Ed25519). Both medium.
- **Key-transparency checkpoints** (`internal/messenger/checkpoint.go`, Ed25519). Low: the
  signer is the party the checkpoints watch.
- **Fixed by the platform:** passkeys (P-256 WebAuthn), Sparkle's EdDSA,
  APNs. Keep passkey public keys private, and make sure a passkey assertion
  alone never yields plaintext.
