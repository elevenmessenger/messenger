# 🤖 Server releases: channels, publishing, and the signed feed

How server builds get released, how the three channels work, and the trust
model behind instance auto-updating. The publishing tool is
`deploy/release-server.sh`; the format/signing code is `release.go` (shared by
the publisher and the box updater so they can't drift). The box-side updater
that consumes this feed is described in `docs/instance-router.md` (§ auto-update,
once it lands).

## The shape

The source repo is private, so a box can't read its GitHub releases without a
credential we don't want to hand out. Releases therefore publish to the
**public releases repo** (`elevenmessenger/releases` — the same repo the Mac
app's Sparkle appcast uses, see `ios/release-mac.sh`):

- **One release per build**: tag `server-<ver>` (ver = the git short sha that
  `deploy/build-linux.sh` stamps into the binary as `main.buildVersion`),
  carrying `lchat-linux-amd64` and its `.sha256`.
- **One rolling release**: tag `server`, whose single asset `manifest.json` is
  the **feed** — re-uploaded with `--clobber` on every publish/promote, so its
  URL never changes:

  ```
  https://github.com/elevenmessenger/releases/releases/download/server/manifest.json
  ```

## Channels

| channel | meaning | moves when |
|---------|---------|------------|
| `edge`   | bleeding edge — tracks `main` | every `publish` |
| `beta`   | near-stable, for people who want to test | `promote <ver> beta` |
| `stable` | well tested, should work in all cases — the default channel | `promote <ver> stable` |

A channel is just a pointer in the manifest. Promotion re-signs the manifest;
no rebuild, no new artifacts. A channel may lag (or be unset early on) — that's
normal. Pointing a channel **back** at an older version is allowed and is how a
bad release gets pulled; updaters follow the channel wherever it points.

## The manifest

A signed wrapper — the Ed25519 signature covers the exact base64 payload bytes
(verify first, decode after), so there is no JSON canonicalisation to get wrong:

```json
{ "payload": "<base64 of the payload JSON>", "sig": "<base64 Ed25519 signature>" }
```

Payload:

```json
{
  "schema": 1,
  "generated_at": "2026-07-08T12:00:00Z",
  "channels": {
    "edge":   { "version": "a1b2c3d",
                "url": "https://github.com/elevenmessenger/releases/releases/download/server-a1b2c3d/lchat-linux-amd64",
                "sha256": "…64 hex…", "size": 123456,
                "notes": "one-liner", "published_at": "…" },
    "beta":   { "…": "…" },
    "stable": { "…": "…" }
  }
}
```

## Trust model

The updater downloads and *executes* native code, so the chain matters:

- The **public key** is baked into the binary (`releasePubKeyB64` in
  `release.go`). The **private key** (an Ed25519 seed) exists only in 1Password
  — Private vault, item *"Eleven Messenger server release signing key"* — and
  on the operator's machine while signing (`LCHAT_RELEASE_KEY_FILE`), like the
  Sparkle EdDSA key.
- The signed payload carries each binary's **sha256**, so the binaries
  themselves need no separate signature: a downloaded binary is hashed and
  checked against the signed manifest before it is ever staged. Compromising
  GitHub (or the download path) without the key yields nothing installable.
- **`generated_at` is stamped at signing time** and consumers persist the last
  value they accepted, refusing anything older — so replaying a stale (but
  validly signed) manifest can't downgrade a fleet. An intentional pull-back is
  a *re-signed* manifest with a newer timestamp, which still applies.

## Publishing

```sh
# once per machine: fetch the key from 1Password to a file
export LCHAT_RELEASE_KEY_FILE=~/secrets/lchat-release-key.b64

# cut a release from clean main and point edge at it
./deploy/release-server.sh publish "what changed, one line"

# promote when it's proven
./deploy/release-server.sh promote a1b2c3d beta
./deploy/release-server.sh promote a1b2c3d stable
```

Same rule as deploys and TestFlight: **publish from landed `main`**, never a
feature branch (the script refuses a dirty tree). Publishing is manual for now;
a CI job cutting `edge` on every push to `main` is the natural next step.

`lchat release` subcommands (`keygen` / `sign` / `verify` / `payload`) are the
plumbing the script drives — `verify` checks a manifest exactly the way a box
will, and `keygen` prints a new public key for baking in (only needed if the
key is ever rotated; rotation requires shipping the new public key via the
*old* key's channel first).
