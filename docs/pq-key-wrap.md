# 🤖 Post-quantum hybrid key wrap

Status: **step 1 shipped** (#1726, #1727): readers and writers exist on web,
Go and native (Swift, with the apps' minimum raised to iOS 26 / macOS 26).
**Step 2: server side built** (`pqkeys.go`, #1733); clients don't mint or
publish ML-KEM keys yet. The rollout below was revised after two independent
reviews. Nothing writes hybrid blobs yet, and step 3 waits until a
native build with the reader is minted and installed.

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
reached it. Revised 2026-12-03 after two independent reviews (Fable 5.2 and
GPT-6-Astra) of how the seed reaches a member's devices; Paul chose the
"middle path" below.

1. **Readers everywhere** — shipped (#1726, #1727). Native must be minted
   *and installed* before anything writes hybrid blobs.
2. **Server: one ML-KEM public key per member** (`pqkeys.go`, #1733). Stored
   in its own table, `user_pq_keys`, published with
   `POST /api/pqkey {token, pq_public_key}` and read with `GET /api/pqkeys`
   → `{keys: {user_id: key}}`, scoped to exactly the people the caller's
   roster shows (connections plus self; all members for a vetted bot). A
   separate table and endpoint so the roster wire format natives decode stays
   untouched, and so `db.go`/`main.go` don't grow. Set once like the P-256
   key (same key again is a no-op, a different one is a 409; a P-256 key must
   exist first); the first publish is journalled as a `pqkey`
   key-transparency event.
3. **Carry the seed everywhere a P-256 private key goes** — web session,
   knock stash, add-device payload, vault credentials, restore, Swift
   `SavedInstance`, Go `Session` (also the Node sidecar's format) — as an
   optional field, with round-trip tests proving no path drops it. Then
   "fill in": a device that already has a space takes a missing seed from the
   vault, accepting it only if it derives the published public key. Nothing
   generates a seed yet.
4. **Hybrid hand-overs.** Approve-from-device, the Mac/CLI browser sign-in
   handoff and the web restore round trip all hand over secrets with a
   P-256-only exchange today. They gain an ephemeral ML-KEM half (all three
   are interactive, so fresh keys per exchange), version-negotiated, with the
   ML-KEM material bound into the approval commitment and confirmation code.
5. **Fresh vault DEK.** Any approval exchange recorded in the past already
   exposes today's DEK to a future P-256 break, and hardening future
   exchanges doesn't undo that. So before the seed goes in, each vault moves
   to a new DEK, re-wrapped through its real secrets (passkey PRF, phrase,
   device keys) and never derived from or bridged through the old one. Old
   recorded hand-overs then open only the old DEK.
6. **Establish the seed.** Mint, write it to the vault, confirm, *then*
   publish. On a 409, take the winner's seed from the vault (or an add-device
   link for members without a vault). Before this ships the server gains a
   lost-seed escape (replacement allowed while no hybrid wrap to that member
   exists) and per-device "holds the seed" acknowledgements with a last-seen
   time.
7. **Writers, gated.** Wrap hybrid only to members whose every recently seen
   device holds the seed; classic otherwise. Needs an explicit, authorized
   replace-my-wrap operation — today thread-member and instance-grant inserts
   are `DO NOTHING`.
8. **Re-wrap, then purge** classic wraps under the same gate.
9. **Fresh content keys.** Protection belongs to the shared key, not one
   recipient's wrap, and nothing can repair copies already harvested. Future
   messages are fully protected only once thread, instance and tier keys
   rotate to new epochs, keeping old keys for reading history.

## Hard parts and what the reviews corrected

- **Sibling devices get the seed through the home vault** (Paul,
  2026-12-03), with a single ML-KEM key per member. Per-device keys were
  rejected: more server state, more wraps, and a member who loses every
  device can't open solo threads. Deriving the seed from the P-256 key is
  never an option — it falls exactly when P-256 does.
- **The vault at rest is not the soft path it first looked like.** Browser
  and native device-key wraps (`device/<id>`) are P-256 ECIES, but the
  device's public key lives only inside the encrypted vault
  (`home/web/static/devicekey.js`), so a stolen vault blob plus a P-256 break
  still lacks the recipient point. Converting device keys to hybrid is
  deferred hardening, not a prerequisite — it would also need the vault's
  24 KiB upload ceiling raised (`home/main.go`).
- **The real exposure is recorded hand-overs**, not stored data: the approval
  relay keeps exchanges in memory only, but someone recording the live home
  server process could keep them. Hence steps 4 and 5.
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
