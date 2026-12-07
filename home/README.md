# 🤖 The home server

A tiny, anonymous, content-blind, passkey-gated blob store — the optional
backup half of the onboarding design
(`docs/onboarding-and-home-server.md` in the design repo). It lets a member
keep an **encrypted** list of their chat servers (and, later, credentials)
restorable on a fresh device with one passkey ceremony.

It is **not** a Matrix-style homeserver: it holds no messages, no roster, no
identity any instance recognises. It disappearing inconveniences you exactly
once — you lose the backup, not the chats.

## The additive-only invariant (non-negotiable)

**A client with no enrolment record makes no requests to any home server,
ever** — no passive pings, no "check for a backup" lookups. Enrolment is
created only by an explicit user action on this page. A web-only user who
declines never appears in any home-server log. Instances are not involved at
all; the only relationship is client ↔ home.

## Who sees what

| Party | Sees |
|---|---|
| An instance | your per-instance public key + ciphertext (unchanged — instances don't know this server exists) |
| The home server (if enrolled) | one WebAuthn credential public key per passkey, one opaque **padded** blob, device link tokens (hashed), IPs/timing |
| A stolen device link token | ciphertext reads + overwrites (the server keeps the last 5 versions; destructive ops need a fresh ceremony) |
| A compromised enrolled device | the blob — but it already holds live sessions to every instance in it, so nothing new |
| Nobody | the relationship between your identities on different instances, except your own devices |

## What it stores (per user)

- **users** — a random id. No email, no username, no display name; the
  credential is the identity.
- **credentials** — WebAuthn credential public keys (+ sign count/flags).
- **one blob** — opaque client-encrypted bytes. The plaintext is padded to a
  fixed 16 KiB *before* encryption so length leaks nothing; the last 5
  versions are retained as overwrite protection.
- **device link tokens** — bearer tokens minted after a verified ceremony,
  stored **hashed** (like the messenger's device tokens).
- **ceremony proofs** — 5-minute hashed proofs minted by a verified ceremony;
  the only credential destructive ops accept.

## Crypto (all client-side, `web/static/crypto.js`)

Passkey PRF output → HKDF → per-credential **KEK**. A random long-lived
**DEK** encrypts the blob (AES-GCM); the DEK is wrapped once per enrolled
passkey's KEK (envelope encryption — a second passkey is recovery redundancy).
The PRF output never leaves the client; the serializer strips PRF results
before anything is sent. No PRF support = no enrolment on that device;
add-device links remain the universal fallback.

## API

```
POST /api/register/begin      WebAuthn attestation options (rate-limited).
POST /api/register/finish     verify; create user + credential; mint link token
                              + ceremony proof. With a FRESH ceremony proof on
                              begin, adds a passkey to that account instead
                              (a link token is refused — see below).
POST /api/login/begin         discoverable assertion options (rate-limited).
POST /api/login/finish        verify; mint link token + ceremony proof.
GET  /api/blob                bearer link token; If-None-Match: "<version>" → 304.
PUT  /api/blob                bearer link token; If-Match required, 409 on race;
                              hard size cap.
GET  /api/devices             bearer link token; ids + timestamps only.
DELETE /api/devices/<id>      X-Ceremony-Proof (fresh ceremony) — NOT a link token.
DELETE /api/credentials/<id>  X-Ceremony-Proof; refuses to remove the last
                              passkey (that would orphan the blob).
DELETE /api/blob              X-Ceremony-Proof (fresh ceremony).
POST /api/device-session      bearer link token; {tag} binds THIS token to its
                              device's opaque tag (🤖 devicesessions.go).
POST /api/device-session/revoke  bearer link token + {key}, a key only a DEK
                              holder can derive; revokes the account's tokens
                              bound to SHA-256(label ‖ key). A revoked token's
                              next 401 carries X-Eleven-Session: removed.
```

🤖 Phrase sign-in (phrase.go — design + threat model in
`docs/accounts-and-recovery.md § Phrase sign-in`): a generated word phrase
that is both a door and a key. The server holds a lookup id and an Ed25519
public key per phrase, never the phrase or anything that unlocks.

```
POST /api/phrase/begin        {purpose: login|register} → {session, challenge};
                              per-client-IP brake (10, then 1 per 6 s).
POST /api/phrase/login        ?session; {lookup_id, sig} → {token, proof} — the
                              same answer as every other door; one 401 for an
                              unknown phrase and a wrong signature alike.
POST /api/phrase/register     ?session; X-Ceremony-Proof + bearer link token
                              (same account); {lookup_id, pubkey, sig, version,
                              blob, if_match} — the phrase row and the vault
                              write that carries its "phrase/v1" wrap land
                              together. Replaces any earlier phrase.
POST /api/phrase/remove       X-Ceremony-Proof + bearer link token; {blob,
                              if_match}; never the account's last way in.
GET  /api/anchors             also lists {kind:"phrase", id:"phrase"} when the
                              account has one (DELETE refuses that kind).
```

🤖 Approval pushes (approvalpush.go): `GET /api/push/config` (public:
whether pushes are offered + the VAPID public key), `POST
/api/push/register` (link token; `{kind:"apns", device_token, sandbox}` or
`{kind:"web", endpoint, p256dh, auth}`), `POST /api/push/unregister` (link
token), and `GET /sw.js` (the home page's service worker). Env:
`LCHAT_PUSH_RELAY_URL`/`_TOKEN`, `LCHAT_HOME_VAPID_PUBLIC_KEY`/`_PRIVATE_KEY`
(mint with `home -gen-vapid`) — see docs/secrets.md § Home.

🤖 The device-session revoke is the one link-token route that signs a
device out — but it also needs a key derived from the vault DEK, so a stolen
link token alone still can't (docs/accounts-and-recovery.md § Removing a
device).

The asymmetry is deliberate: a link token authorises exactly blob read/write
and the devices listing — nothing else. Anything that *changes who can get in*
(adding a passkey, removing one, revoking devices, deleting the blob) requires
a live passkey ceremony — a stolen token can't lock you out, and it can't
enrol an attacker's passkey to escalate itself into ceremony power either.

## 🤖 Request an invite (correomona)

The website's "Request an invite" form posts to `POST /api/request-invite`
(`requestinvite.go`). Home is only the front door: it checks the form (a
honeypot field named `website`, one bare address, the shared per-IP rate
limit), makes one server-to-server intake call to
[correomona](https://amadan.net/correomona/correomona), and answers the
browser with a 303 to correomona's holding page, where the visitor's click
is the consent and the double opt-in follows. Any failure (bad form,
honeypot, correomona refusing or down) is the same 303 to the website's
sorry page, so the response never says why.

Home sees the address, an optional name and a group-kind key (`team`,
`community`, `family`, `other`, sent as correomona's `segment`) for the
length of one request. It stores none of them and logs only the outcome
and correomona's status code, never the address or the key. There is no
proof of work: home's hashcash needs JavaScript, and this form must work
as a plain post.

| Env | |
|---|---|
| `LCHAT_CORREOMONA_INTAKE_URL` | the correomona team instance's public origin, e.g. `https://<slug>.bdx.oncarlos.com` |
| `LCHAT_CORREOMONA_INTAKE_KEY` | the Source's bearer key (correomona admin → Sources, shown once). Secret |
| `LCHAT_CORREOMONA_SOURCE` | the Source's name; default `elevenmessenger-website` |
| `LCHAT_CORREOMONA_RETURN_URL` | the holding page's Back link; default `https://elevenmessenger.com/request-invite/`. Must be on the Source's return origin, or correomona refuses |
| `LCHAT_CORREOMONA_SORRY_URL` | where every failure lands; default `https://elevenmessenger.com/request-invite/?sorry=1` |

URL and key come together or not at all; with neither, the route answers 404.

## Build, run, deploy

```sh
go build ./home                    # single static binary, UI embedded
LCHAT_HOME_ORIGIN=http://localhost:1748 ./home &   # env: ADDR, LCHAT_HOME_DB
go test ./home
```

`LCHAT_HOME_ORIGIN` is the public origin (the WebAuthn RP identity) — pick the
hostname once; changing it orphans existing passkeys. In production it runs as
the `lchat-home` systemd service on the router box (unix socket, fronted by the
router): build the `home` binary, copy it up, `systemctl restart lchat-home` —
data-safe; the DB at `/data/home.db` is never touched by a redeploy.

### Optional: serving the planet-scale guide at /infrastructure/

`LCHAT_HOME_INFRASTRUCTURE_DIR=<path>` serves the operator guide
(`docs/planet-scale-guide/` in this repo) at `/infrastructure/`, read
straight from that directory on disk — unset (the default) means the route
404s. The guide's source stays in the repo; only a deploy step copies its
built files onto the box:

```sh
scp -r docs/planet-scale-guide/* root@<box>:/data/infrastructure/
# then set LCHAT_HOME_INFRASTRUCTURE_DIR=/data/infrastructure in home's
# environment and restart
```

Re-run the `scp` (it overwrites in place) whenever the guide changes; no
restart is needed for guide-only content updates since it's read from disk on
every request, not cached in the process. A restart is only needed the first
time `LCHAT_HOME_INFRASTRUCTURE_DIR` is set.
