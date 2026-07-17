# 🤖 CLAUDE.md

Working notes for anyone (human or agent) changing this branch — the
**Jelly-on-Eleven exploration**. Product docs live in `README.md`; the design
and its compromises in `docs/jelly-on-eleven.md`. The Eleven app this repo
used to contain is in git history (`origin/main`), not on this branch.

## The one rule: sealed storage is load-bearing

Email can't be Eleven-grade E2EE (mail arrives and leaves in plaintext), so
this codebase holds the strongest line email allows and MUST NOT slip from it:

- The server stores only the team's **public** key. Every content column —
  subjects, bodies, previews, attachment bytes, contact names, signatures,
  notes — stores an ECIES blob sealed to it (`crypto.go` / `crypto.js`,
  interop-pinned by `test/interop/seal-vector.json` from both test suites).
- Plaintext at rest is limited to the structural set tabled in
  `docs/jelly-on-eleven.md` (Message-IDs, contact addresses, timestamps,
  statuses, labels, rules, roster). Adding a new plaintext column means
  adding a row to that table with a reason — no silent additions.
- Ingest (`inbound.go`) and relay (`send.go`) are the only two places
  plaintext may exist, transiently, and they must not log or store it.
  Internal notes are sealed **in the browser** and must stay that way.
- Credentials (member tokens, admin token, webhook tokens, invite tokens) are
  stored hash-only; secrets ride link `#fragment`s, never request bodies or
  query strings the server logs.
- **Server-key mode** (`JELLY_TEAM_KEY` in the env) relaxes the read rule for
  a team that chooses it: the server holds the key, sign-in is token-only
  (boot delivers the key), `/api/search` answers server-side. Two invariants
  survive the mode: the key NEVER lands in a database column (env/.env only —
  the DB at rest stays ciphertext), and decrypted text lives only in the
  in-process cache, never written to disk. See `docs/jelly-on-eleven.md`
  "Server-key mode".

## Architecture

Single static Go binary, pure-Go SQLite, frontend compiled in.

- `main.go` — subcommand dispatch; all routes wired in `Server.handler()` so
  tests drive the real router via `httptest`; pages served with
  `__TEAM_NAME__` substitution. Env: `JELLY_DB`, `JELLY_ADMIN_TOKEN`, `ADDR` /
  `JELLY_SOCKET` (unix socket when router-fronted), `JELLY_HOST`,
  `POSTMARK_SERVER_TOKEN`.
- `db.go` — one SQLite DB **per team**; WAL, single writer, additive
  `CREATE TABLE IF NOT EXISTS` migrations (deploying over data is safe).
- `crypto.go` — server-side sealing; `openSealed` exists for tests/CLI only.
- `inbound.go` — Postmark webhook + the shared ingest pipeline (threading,
  contacts, sealing). `rules.go` — the rules engine, ingest-time only.
- `send.go` — outbound reply relay (`relayEmail`: Gmail API when connected,
  Postmark otherwise), new-conversation compose + threading headers, and the
  undo window (`pendingSend`: held in memory, nothing relayed or stored until
  it lapses; the draft survives server-side). `autorespond.go` — the
  autoresponder (its template is deliberately server-readable — it sends
  unattended at ingest — like rule definitions). Drafts and snooze live in
  `main.go` beside the other conversation actions; drafts are sealed in the
  browser and never plaintext on the wire.
- `google.go` — the Gmail integration: MX detection, OAuth connect
  (hash-stored single-use state), watch + Pub/Sub push → history sync →
  full MIME parse → `ingestInbound`, API relay with Jelly's error taxonomy
  (refresh-on-401, needs_reauth, backoff, history-gap stops the cursor).
  OAuth tokens are config plaintext by necessity — transport, not decryption
  (rowed in the docs table). UI: `web/static/emailsetup.js`.
- `team.go` — mailboxes/addresses/profile/avatars (sealed upload → gravatar
  proxy cache → initials), password sign-in (`password_wrapped`: {token, key}
  wrapped browser-side under PBKDF2→AES-GCM; the server never sees the
  password; lookup rate-limited), and API tokens (member rows with
  `kind='api'`, hash-only; the browser pairs the once-shown token with the
  team key it alone holds). Consumer libraries: `clients/` (Go/JS/Python/
  Ruby, interop-pinned by the same vector; `clients/test.sh` runs the mesh).
- `demo.go` — `jelly demo`: ingests `lazyatom/jelly`'s `db/demo-data/*.json`
  through the real pipeline (fixtures mirrored in `testdata/demo/`).
- `support.go` — cross-team support without content access: consentful share
  grants (a member's browser re-seals ONE conversation to the vendor support
  key; expiry sealed inside the bundle; grant/revoke in the activity trail),
  the /setup welcome conversation, and the `jelly support` CLI
  (keygen/status/shares/open). `support status` must stay structural-only —
  never SELECT a sealed column into vendor tooling.
- `search.go` — the sealed search index's one server surface: a rowid-paged
  bulk feed of ciphertext rows. The index itself is client-side
  (`searchcore.js` pure + Node-tested, `search.js` IndexedDB/crypto/feed):
  sealed shards under a device-local non-extractable key, word-prefix AND,
  hits re-verified before display. Design: `docs/sealed-search-index.md`.
  Never add a server-readable search path.
- `addteam.go` / `router.go` — the per-team mesh: `/data/<host>.{db,env}`,
  registry row, Host→unix-socket reverse proxy. TLS/hibernation/releases
  carry over from Eleven (docs kept: `instance-router.md`, `planet-scale.md`,
  `cloud-provisioner.md`, `server-releases.md`).
- `web/pages/*.html` + `web/static/*` — vanilla ES modules, **no build step**,
  `go:embed`, `Cache-Control: no-cache`. `app.js` (the app), `crypto.js`,
  `api.js` (session/fetch), `ui.js` (pure helpers, Node-tested). Two skins
  over one DOM: the default **Jelly look** (top bar, centered column, view
  switcher on the list title) and the classic three-pane, toggled by
  `body.jelly-look` + a localStorage pref. Deep links (`/conversations/N`,
  `#message-N`/`#note-N`, view paths) are parsed/pushed by app.js and served
  as the app shell by main.go; Jelly's keyboard set works throughout
  (`?` shows the sheet). Replies ride a 10s undo toast.

## Conventions (inherited from Eleven, still binding)

- **Never `innerHTML` untrusted content** — build nodes via `ui.js`'s `el()`.
  Decrypted email HTML renders only through `sanitizeEmailHTML` into a
  sandboxed iframe (`sandbox="allow-same-origin"`, no scripts; remote images
  stripped).
- **Token-gate every data endpoint** (`s.auth` / `s.adminAuth`; the webhook
  has its own token). The admin token authorises roster management only — it
  is not a decryption key.
- **Pull pure logic into testable modules** (`ui.js` ↔ `test/ui.test.mjs`).
- Every displayed count pluralises and localises (`countLabel`).
- Accessibility: keyboard-operable, labelled icon buttons, WCAG AA contrast
  in both schemes.
- Comment the *why*; match surrounding density. AI-authorship markers per
  `docs/ai-markers.md` (🤖 cascades from headings; person-marked text is
  off-limits).

## Build & test

```sh
go build -o jelly .           # CGO_ENABLED=0 works (modernc.org/sqlite)
go test ./...                 # handlers, threading, rules, demo ingest, crypto
npm test                      # node test/*.test.mjs — interop vector + ui helpers
node --check web/static/app.js
```

`newTestServer(t)` in `handlers_test.go` seeds a team + owner and returns the
team private key so assertions can open sealed blobs. The crypto interop
vector regenerates with `JELLY_WRITE_VECTOR=1 go test -run TestWriteInteropVector`
— only when deliberately changing the wire format, and both suites must pass
against the new committed vector.

Full-stack check: `./jelly demo --file testdata/demo/demo-team-sample.json`,
then `JELLY_DEV_LOGINS=1 JELLY_DB=<demo db> ./jelly` and open `/signin` — the
demo writes `<db>.devlogins.json` (0600) and the sign-in page shows the Rails
app's one-click dev-logins picker. That file holds real fragments (member
token + team key): the one deliberate dev-only exception to "secrets never
touch server-readable storage", served only under `JELLY_DEV_LOGINS=1` and
never written outside `jelly demo`. Browser driving: headless Chromium via
Playwright (global install, `executablePath: '/opt/pw-browsers/chromium'`-style
paths).

## Comparing against Rails Jelly

Same fixture, both products: `bin/setup-demo.rb <name>` over there,
`./jelly demo --file db/demo-data/<name>.json` here. Divergences in
threading, sections, labels, or rule effects on identical fixtures are bugs
in this port unless `docs/jelly-on-eleven.md` names them as compromises.
