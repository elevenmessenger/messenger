# 🤖 Jelly, on the Eleven foundation

**An exploration branch.** Jelly — the collaborative email product — rebuilt
the way Eleven is built: a single static Go binary, one SQLite database per
team, content sealed to a key the server never holds, one process per team
behind a subdomain router. The Rails/PostgreSQL Jelly lives at
`lazyatom/jelly`; this is the same product idea on Eleven's bones. Design,
encryption model, and honest compromises: **`docs/jelly-on-eleven.md`**.

## Try it in two minutes

```sh
go build -o jelly .
./jelly demo --file testdata/demo/arrested-development.json
JELLY_DB=demo-bluth-co.db ./jelly
```

`demo` prints one sign-in link per team member. Open one — the `#fragment`
carries the member token and the team's private key, which the server never
sees. The demo fixtures are Jelly's own `db/demo-data/*.json`, ingested
through the real pipeline, so the two implementations can be compared side by
side on identical data.

## The shape

- **One team = one process = one SQLite file.** `jelly add-team
  acme-tools.letsjelly.com` provisions `/data/<host>.db`, `/data/<host>.env`,
  and a registry row; `jelly router` reverse-proxies each Host to its team's
  unix socket. Same conventions as Eleven's instance router.
- **Sealed at rest.** The server stores the team's *public* key and seals
  every subject, body, attachment, contact name, and internal note to it at
  ingest (ECIES — crypto.js's wire format, pinned cross-language by
  `test/interop/`). Members decrypt in the browser. Email's unavoidable
  compromise — plaintext transits the process at the Postmark webhook and
  relay — is documented, not hidden.
- **Jelly's behaviour, ported not reinvented.** Threading (In-Reply-To →
  References, no subject fallback), the rules vocabulary, the four inbox
  sections, "I got this", labels and their colour palette, membership roles.
- **Search without a server surface.** The browser builds a word-prefix index
  from the ciphertext it syncs, persists it only as sealed shards under a
  device-local key, and re-verifies every hit before display — queries never
  leave the device (`docs/sealed-search-index.md`).

## Inbound / outbound email

Each team's Postmark inbound stream posts to
`https://<team-host>/api/inbound/postmark?token=…` (printed by `add-team` /
`demo`). Outbound relays through Postmark when `POSTMARK_SERVER_TOKEN` is set;
without it the server stores replies without sending (demo mode).

## Build & test

```sh
go build -o jelly .   # CGO_ENABLED=0-friendly (pure-Go SQLite)
go test ./...         # threading, rules, views, auth, membership, demo ingest, crypto
npm test              # crypto interop vector + pure UI helpers
```

Env contract: `JELLY_DB`, `JELLY_ADMIN_TOKEN`, `ADDR` / `JELLY_SOCKET`,
optional `POSTMARK_SERVER_TOKEN`, `JELLY_HOST`.
