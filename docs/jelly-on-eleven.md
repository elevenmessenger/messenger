# 🤖 Jelly on the Eleven foundation

An exploration: can Jelly — the collaborative email product (Rails 8.1 +
PostgreSQL + ActionMailbox, `lazyatom/jelly`) — be rebuilt on the same
fundamental principles as Eleven?

- **one SQLite database per team**, in one static Go binary
- **fully encrypted at rest**, with keys the server cannot use
- **the same deployment machinery**: subdomain per team, process per team
  behind the instance router, `/data/<host>.{db,env}` conventions, systemd
  units, releases/mesh/hibernation carried over

This branch is that exploration. The Eleven app was stripped away (it's all in
git history); what remains is a working Jelly prototype in Go plus the
foundation docs it builds on.

**A note on “Carlos”:** the foundation this borrows is what the docs here call
the planet-scale machinery — `docs/instance-router.md`, `docs/planet-scale.md`,
`docs/cloud-provisioner.md`, `docs/server-releases.md`. No issue or document in
either repository actually uses the name “Carlos” (searched issues in both
repos and the full messenger tree), so this doc cites the machinery by its doc
names. If the Carlos write-ups live elsewhere, point this branch at them and
this section gets reconciled.

## What runs today

```
jelly demo --file testdata/demo/arrested-development.json
JELLY_DB=demo-bluth-co.db ./jelly          # serve one team
jelly add-team acme-tools.letsjelly.com    # provision: env file, DB, registry row, setup link
jelly router                               # Host → per-team unix socket reverse proxy
```

- The **Postmark inbound webhook** (`POST /api/inbound/postmark?token=…`).
  Each team's Postmark server stream posts to that team's own subdomain, so
  arrival at the process *is* the team routing — Jelly's cross-team
  `InboundAddress` lookup dissolves into the mesh's process-per-team shape.
- **Threading identical to Jelly's `IncomingEmailProcessing`**: dedupe by bare
  RFC Message-ID, then In-Reply-To, then newest References match; no
  subject-based fallback; replies into trash/spam start fresh conversations;
  new inbound reopens archived ones.
- **Contacts** auto-created for senders and other recipients (never the team's
  own addresses); email address plaintext (the ingest lookup key), display
  name sealed.
- **The rules engine**: Jelly's condition vocabulary (`from_address`,
  `to_address`, `cc_bcc_address`, `any_address`, `subject_contains`,
  `body_contains`, `anywhere_contains` × contains/regex, all/any) and actions
  (label, assign, move mailbox ± replace default, archive, mark spam), run at
  ingest on the transient plaintext.
- **The Jelly UX basics**: inbox with Jelly's four sections (Brand new / Mine /
  Unassigned / Assigned to someone else), “I got this” + assignment, “not
  mine” (ignore), labels with Jelly's colour palette, rules management,
  mailboxes, All Mail / Sent / Archived / Spam / Trash views, internal notes,
  reply composer with send-and-archive, membership management with invite
  links, activity trail. Vanilla JS, no build step, served via `go:embed`.
- **Sealed client-side search**: word-prefix AND across messages, subjects,
  correspondents, and internal notes, from an index that persists only as
  ciphertext (docs/sealed-search-index.md).
- **Snooze** (status + `snoozed_until`, a 30s waker reopens lapsed snoozes,
  Snoozed view, reply-reopens like archived), **new-conversation compose**,
  and **sealed drafts** — one per member per conversation, sealed in the
  browser before autosave, restored on open, consumed by send.
- **Autoresponder** (Jelly's SendAutoresponderJob semantics: new
  conversations only, full machine-mail header set, never to auto-submitted
  mail, once per contact per 24h; the sent copy stored sealed and flagged),
  **forward rules** (`forward_to` action with X-Jelly-Forwarded loop
  protection), and **spam scoring** (X-Spam-Status/X-Spam-Score against a
  team-tunable threshold + blocked contacts; spam never threads, exactly
  like `meets_spam_criteria?`).
- **Cross-team support without content access** (`support.go`, the case
  study in docs/experiment-evaluation.html): a member can grant support one
  conversation by re-sealing it *in the browser* to the vendor's support
  public key — expiry sealed inside the bundle, grant + revocation in the
  activity trail, internal notes never included; `jelly support open`
  decrypts it vendor-side. Plus a welcome conversation ingested through the
  real pipeline at /setup, and `jelly support status`, the read-only
  structural fleet console.
- **Outbound** relayed through Postmark's API with Jelly's threading headers
  (In-Reply-To = previous message, References = the whole prior chain); with
  no `POSTMARK_SERVER_TOKEN` the server runs store-only (what the demo uses).
- **Demo-data ingest** (`jelly demo`) consumes Jelly's `db/demo-data/*.json`
  fixtures unchanged — all nine import cleanly — routing incoming fixture mail
  through the *real* pipeline (In-Reply-To chaining, rules and all) and
  shifting dates so the newest event lands yesterday, like `setup-demo.rb`.
  Building the same fixture in both products is the comparison harness.

Verified end-to-end in headless Chromium: sign-in via fragment, decrypted
inbox/detail, claim, sealed notes, replies, label views, invites. Go suite
(`go test ./...`) covers threading, rules, views, auth, membership, demo
ingest; the Node suite pins the crypto interop vector and the pure UI helpers.

## The encryption model — and its honest limits

Eleven's rule is “if the server is compromised, the attacker gets nothing.”
Email cannot fully have that: **mail arrives at the webhook in plaintext and
leaves through Postmark in plaintext.** No client-side design changes that —
the counterparty is an arbitrary SMTP sender, not a key-holding member. So the
honest model here is:

**Sealed storage, transient plaintext in transit through the process.**

Every team has an ECDH P-256 keypair. The server stores **only the public
half** and seals content to it at ingest (ECIES: ephemeral ECDH → HKDF-SHA256
→ AES-256-GCM, crypto.js's exact wire shape, `ephPub(65)‖iv(12)‖ct`). The
private key lives in members' browsers, arriving via link `#fragment`s the
server never sees. A stolen database — or a stolen box, for everything already
at rest — yields ciphertext. A *live* compromised process can read mail as it
flows through; that is the residual risk, and it is real. Name it, don't
paper over it.

Sealed (server cannot read back): message bodies (HTML + text), subjects,
previews, full addressing inside each message, attachment bytes and their
names/types, contact display names, member signatures, internal notes (sealed
**in the browser** — notes never transit plaintext at all).

Plaintext structure (each with a reason):

| stays readable | why |
| --- | --- |
| Message-IDs / reply chain | threading *is* server work at ingest |
| contact email addresses | the find-or-create key at ingest; also the To of replies |
| timestamps, statuses, counts | list ordering, views, unread |
| assignments, ignores, reads | per-member workflow state, ids only |
| label names + colours | the rules engine applies them server-side |
| rule definitions | evaluated at ingest — hiding them would be theatre |
| autoresponder template + spam threshold | the server composes/sends the autoresponse and scores mail unattended at ingest |
| contact blocked flags, snooze times | workflow structure the server acts on (spam routing, the snooze waker) |
| member names/emails/roles, mailbox + account address names | roster & routing; same tier as Eleven's plaintext branding |
| team name | branding, must render pre-key (Eleven's `group_name` precedent) |
| `google_*` config: OAuth refresh + access tokens, watch state, history cursor, last error | the server must present these to Google unattended (relay, Pub/Sub sync) — same reasoning as the autoresponder template; they grant *transport*, not decryption. State/push tokens are hash-only |
| `members.password_wrapped` | ciphertext, not plaintext — {token, key} wrapped under the member's password in their browser (PBKDF2→AES-GCM); stored server-side so /signin can serve it, unwrappable only by the password holder |
| API-token roster rows (`members.kind='api'`) | structural like any member row; the bearer token is hash-only and the team key half never reaches the server |

Deliberate simplification vs Eleven: **no per-member keypairs yet.** The team
private key itself rides invite/sign-in fragments and localStorage. Eleven's
per-member model (member keypairs; team key wrapped to each member, ECIES;
revocation by re-wrap) is the production path and drops in without schema
upheaval — the wire format is already crypto.js's. Until then, removing a
member revokes their *access* (token) but not the *key* they once held;
Eleven has the same key-rotation caveat on member removal, just with better
tooling around it.

Consequences accepted rather than solved (the edges):

- **Server-side search is gone — permanently — and replaced.** Search runs
  entirely client-side over a **sealed search index**: Eleven's
  `sealed-search-index.md` design, implemented on this branch
  (`docs/sealed-search-index.md` here documents the adaptation). The browser
  derives a word-prefix index from the ciphertext it syncs via
  `/api/index-feed`, persists it in IndexedDB sealed under a device-local
  non-extractable key, and re-verifies every hit against the real row before
  display. The server serves blobs in bulk and never sees a term or a query.
- **Retroactive rule application is gone** for content conditions — the server
  can't re-read the archive. Rules act at ingest only.
- **No Gmail sync, no bounce handling, no API tokens** — Jelly features
  skipped to keep the exploration focused, not blockers discovered. (Drafts,
  snooze, new-conversation compose, autoresponders, forward rules, and
  spam scoring started on this list and have since been built — see below.)

## Server-key mode — encryption at rest without client E2EE

The sealed posture above is one end of a dial. The other position worth
having exists as a **runtime mode**: set `JELLY_TEAM_KEY` (base64url PKCS#8,
in the team's `.env` beside its database — `jelly demo` prints the line) and
the server holds the team private key.

What stays: every content column is still ciphertext on disk, so a stolen
database file or backup still yields nothing — this is the
"sensitive-data-encrypted-at-rest" guarantee, with the key living beside the
process like Rails' `master.key`, **never in a database column**. The wire
format, the schema, the clients — all unchanged; the two modes are one
codebase.

What changes: the *live* server can read. Sign-in becomes token-only
(`/api/boot` hands authenticated members the key — no key ceremony, no
fragment discipline), and `GET /api/search?q=` answers **server-side**:
decrypt-and-match over every message and note, word-prefix AND, same
semantics as the client index. Measured on 3,000 × ~1.8 KB messages: ~630 ms
cold (the once-ever full decrypt), ~300 ms warm from the in-process cache —
no index on disk, nothing derived-plaintext at rest. The browser skips
building its local index entirely.

What it costs, plainly: the vendor (and anyone who compromises a live
process or reads its memory) can read all mail, all the time — the trust
model becomes Rails-Jelly-plus-at-rest-encryption, and "even we can't read
your mail" stops being true. In exchange: instant search on first use and on
shared/new devices, no lost-key lockout, plaintext APIs become possible (the
`clients/` decryption half turns optional), and the whole vendor support/admin
console story ports with full parity. A production build of this mode would
go further than the spike: a per-team symmetric data key (AES-only, ~10×
faster cold decrypt than ECIES) or plain SQLite FTS5 if derived plaintext at
rest is acceptable under full-disk encryption.

Per-team choice is the interesting product shape: teams that want the sealed
posture keep it; teams that want fast search and no key ceremony flip the
mode — same binary, same mesh, priced honestly in the marketing copy.

## One human, many teams — and one bill (design sketch)

Rails Jelly has a global `User` (memberships across teams) and a global
`Account` (teams hang off it; Stripe billing sits on it). This world
deliberately has neither — a "user" is a per-team membership row, a team is a
sovereign database, and nothing links them. Two product facts have to be
recovered without a global user table: **switching teams with minimal
friction**, and **one subscription covering several teams**.

**Switching teams.** The primitive already exists: credentials move between
origins as `#fragment`s the server never sees, and a browser holds one team's
`{token, key}` in that origin's localStorage. What's missing is only a *ring*
of them. The sketch:

- A tiny **switchboard** at the apex (`letsjelly.com`, served by the router,
  which already fronts every team subdomain). It stores, per email address,
  a single blob: the list of `{host, token, teamKey}` — **wrapped in the
  browser under the member's password/passkey**, exactly the
  `wrapWithPassword` blob `/api/signin/password` serves today, one level up.
- Switching = the switchboard page opens
  `https://<team>.letsjelly.com/signin#token.key` — the same fragment
  hand-off as an invite link, so the team server learns nothing new. A team
  switcher in the top bar renders the ring; the hop is one navigation.
- Joining a new team appends to the ring client-side and re-wraps; a new
  device pulls the whole ring with one password. Sign in once, every team
  follows.
- The honest cost, stated: the switchboard *sees the linkage* — that address
  X belongs to teams A, B, C is metadata it holds (as ciphertext, but
  arrival patterns leak it live). Keeping the ring purely device-local
  avoids even that at the price of per-device setup. That's the whole dial.

**Accounts and billing.** Billing never belonged inside a team database — it
spans teams by definition, and the vendor operates it. The natural home is
the provisioning layer that *already* exists above teams (`add-team`, the
router registry, Eleven's cloud-provisioner docs): an **account registry**
one level up — `account → [team hosts], Stripe customer, subscription,
seat count` — all structural, no content, no team keys.

- Seats: each team already exposes structural facts without content access
  (`jelly support status` is the precedent); a nightly walk of the
  registry's own databases counts active members per team. One
  subscription, quantity = seats across the account's teams — Jelly's
  `Account` semantics, relocated.
- Enforcement: lapse → the registry flips the team to read-only via the
  admin token (roster-grade, never a decryption key) or lets the router
  hibernate it. Grace periods are registry state, not team state.
- New team under an account: the registry runs `add-team`, hands the
  creating browser the `/setup` link; the browser mints the new team's
  keypair and appends it to its ring. The vendor never touches a key.

Net: Rails Jelly's `User` becomes a client-side keyring blob the server
can't open; its `Account` becomes a registry row beside the router's. Both
live *above* the team databases, which stay sovereign and sealed.

## The foundation, mapped

| Eleven | here | status |
| --- | --- | --- |
| `main.go` — subcommand dispatch, `Server.handler()`, `httptest`-able routes, page placeholder substitution | same shape: `main.go` | ported |
| `db.go` — `modernc.org/sqlite`, WAL, single writer, additive `CREATE TABLE IF NOT EXISTS` | `db.go` | ported |
| `LCHAT_ADMIN_TOKEN` / `LCHAT_DB` / `ADDR` env contract, hash-only credential storage | `JELLY_*` | ported |
| `--socket` unix-socket serving behind the router | `listen()` in `main.go` | ported |
| `add-instance` → `/data/<host>.env` + `/data/<host>.db` + registry row + setup link | `jelly add-team` | ported (lite: no systemd exec, no binary staging) |
| `router.go` — Host → unix socket, atomically-swapped map, 2s registry poll + SIGHUP, dial retry through restarts | `router.go` | ported (HTTP only) |
| TLS: autocert + DNS-01 wildcard (`wildcard.go`, `certcache.go`) | — | carries over unchanged when needed; nothing here depends on the app behind the socket |
| systemd units + hardening | `deploy/systemd/jelly@.service`, `jelly-router.service` | adapted |
| releases/channels (`server-releases.md`), hibernation (`activator.go` + Litestream), mesh (`mesh.go`), cloud provisioner (`controld.go`/`cloud.go`/`reaper.go`) | — | not ported; app-agnostic per the docs kept on this branch, minus two seams: health checks probe `GET /api/version` (already answered here) and the provisioner's setup-invite mint + `reaper`'s never-claimed signal need Jelly's `/setup` + `setup_complete` equivalents (both exist) |
| crypto.js — b64url, ECIES `sealForPub`/`openSealed`, pkcs8 private keys, fragment-carried secrets, localStorage session | `web/static/crypto.js` + `crypto.go`, interop-pinned by `test/interop/seal-vector.json` from both suites | ported |
| sealed search index (`sealed-search-index.md`, designed not built there) | `search.go` + `searchcore.js`/`search.js` — see this branch's `docs/sealed-search-index.md` | built |
| no-build-step vanilla JS, pure helpers Node-tested, `el()`-not-innerHTML | `web/static/*` | ported |

Postmark stays exactly as Jelly uses it — inbound server streams per team
posting to a webhook, outbound via the `/email` API — just pointed at
per-team subdomains (`acme-tools.letsjelly.com`) instead of one Rails app.

## Where the bodies are buried (for whoever picks this up)

- `inbound.go` — the whole ingest pipeline; `ingestInbound` is the one door.
- `rules.go` — evaluation; `send.go` — outbound + References chain walk.
- `demo.go` — fixture importer; `handlers_test.go` — the behavioural spec.
- Multi-mailbox demo parity: fixtures only exercise the default mailbox
  (matching `setup-demo.rb`); rules can move conversations between mailboxes
  created in the UI.
- The webhook trusts its bearer token alone; Postmark also signs webhooks —
  verifying that signature is a cheap hardening PR.
- The 500-row list cap is the crude stand-in for pagination.
