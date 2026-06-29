# lchat

A tiny, kid-friendly group chat. One shared feed, no logins, no passwords —
just secret invite links. Messages are **end-to-end encrypted**: the server
only ever sees ciphertext, so compromising the server reveals nothing.

## How the encryption works

- There is one shared **AES-GCM key** for the chat.
- The key lives in the `#fragment` of each invite link (e.g.
  `/join/<token>#k=<key>`). Browsers never send the fragment to the server.
- The browser encrypts every message (including the sender's screen name)
  before sending, and decrypts on receipt. The server stores and relays only
  opaque blobs.
- The admin token authorises invite management only. Even with it — or with the
  whole database and server — an attacker cannot read messages without a link.

**Trade-offs (inherent to this model):**

- Anyone who gets a link can read the whole feed — the link *is* the key.
- If the key is lost everywhere (all browsers cleared, no backup), the history
  is permanently unreadable. The admin page shows the key with a **Copy key**
  button — back it up.
- Revoking an invite cuts that link's access to the *server* (no new messages,
  can't post). It can't claw back the key it already carried.

## Run it

```sh
go run .                 # listens on :1747, creates lchat.db
```

On first start it prints an **admin link** containing your admin token —
open it once and keep it secret:

```
Admin link (open once, keep it secret):
http://localhost:1747/admin#token=...
```

Flags / env:

- `-addr :1747` — listen address
- `-db lchat.db` — database file path
- `-reset-admin` — generate and print a fresh admin token
- `LCHAT_ADMIN_TOKEN=...` — set a fixed admin token instead of a generated one

## Build a single binary

The frontend and the SQLite engine are compiled in (pure-Go SQLite, no cgo),
so deployment is one file:

```sh
go build -o lchat .          # native
GOOS=linux GOARCH=amd64 go build -o lchat .   # cross-compile for a Linux box
```

Copy `lchat` to your server and run it behind a TLS-terminating reverse proxy
(Caddy/nginx). **HTTPS is required in production** — the invite token travels to
the server, and the fragment-key model assumes the transport is encrypted.

## Deploy to Miren

[Miren](https://miren.dev) builds the container, runs it, and handles routing +
TLS, so you don't need a separate reverse proxy. This repo ships a `Dockerfile`
and `.miren/app.toml` ready to go.

Runtime config is via env vars, so it doesn't matter how Miren launches the
binary:

- `LCHAT_DB` — SQLite path; point it at the persistent disk (`/data/lchat.db`)
- `LCHAT_ADMIN_TOKEN` — admin token, set with `miren ... -e LCHAT_ADMIN_TOKEN=…`
- `ADDR` — listen address (defaults to `:1747`, matching the declared port)

> **Gotcha (learned the hard way):** the env var is `LCHAT_ADMIN_TOKEN`, *not*
> `ADMIN_TOKEN`. Miren auto-provisions its own secret for a bare `ADMIN_TOKEN`
> (it's "referenced in code") and injects that, silently overriding whatever you
> set. The `LCHAT_` prefix dodges that. Also set it with `-e` (a plain env var) —
> Miren stores `-s`/sensitive vars but does **not** inject them into the container.

The SQLite file lives on a persistent **disk** (`.miren/app.toml` declares one
at `/data`). Keep this service at a **single replica** — SQLite has one writer,
which matches Miren's exclusive-lease disks.

```sh
# 1. Point the CLI at your Miren cluster, then from the repo root:
miren init                 # generates a schema-correct .miren/app.toml — merge
                           # in the [[disks]] and [[env]] blocks from this repo
miren deploy --analyze     # confirm Miren detects the build + port

# 2. Generate a URL-safe admin token (it goes in a URL #fragment):
TOKEN=$(openssl rand -base64 32 | tr -d '\n' | tr '+/' '-_' | tr -d '=')

# 3. Deploy (pass the token as a plain -e env var) and attach the domain:
miren deploy -e LCHAT_DB=/data/lchat.db -e "LCHAT_ADMIN_TOKEN=$TOKEN"
miren route set group.luan.chat lchat
# Your admin URL is then: https://group.luan.chat/admin#token=$TOKEN
```

Then point DNS for `group.luan.chat` at the cluster (a CNAME to the
`*.miren.systems` hostname Miren prints, or an A record to the server IP). Once
DNS resolves, Miren provisions TLS automatically.

**Updating later (no data loss):** just run `miren deploy` again — a normal deploy
**preserves the disk**, so SQLite (messages, invites, push subscriptions, VAPID
keys, group name) all survive. **Do not `miren app delete` to update** — that
deletes the disk and wipes everything; use it only to intentionally reset.

**More instances from one repo:** `./deploy-instance.sh <name> <name>.luan.chat`
gives each its own app + disk + token + route (re-run it to update an instance;
it preserves that instance's data too).

Your admin URL is then:

```
https://group.luan.chat/admin#token=<ADMIN_TOKEN>
```

> WebSockets: the live feed uses a standard HTTP upgrade on `/ws`. Miren's
> router proxies this fine; if the feed ever shows "Reconnecting…" forever,
> that's the first thing to check.

## Flow

1. **Admin** opens the admin link, gets the chat's encryption key (generated in
   the browser), and creates invites. Each invite → a secret link.
2. **A guest** opens their link, picks a screen name, and joins.
3. Everyone shares **one feed**, like an iMessage group chat.

## Posting from a script (bots, cron, CI)

You can post into a chat from outside the browser **without weakening the
encryption**. The trick: the encryption stays on *your* side, never the server's.
A secret link already carries both halves needed — the invite token (the path)
and the group key (the `#fragment`) — so a small helper can encrypt locally and
hand the server only ciphertext, exactly like the browser does.

```sh
# text as an argument
tools/lchat-post.mjs --link "https://group.luan.chat/join/TOKEN#k=KEY" "deploy finished ✅"

# or pipe it in, with a custom screen name
echo "build #42 passed" | tools/lchat-post.mjs --link "$LCHAT_LINK" --name CI
```

Config can come from flags or `LCHAT_*` env vars (`LCHAT_LINK`, or the split
`LCHAT_HOST` / `LCHAT_TOKEN` / `LCHAT_KEY`; `LCHAT_NAME` for the screen name;
`--type` / `LCHAT_TYPE` for the payload kind, default `chat` — a client only
renders kinds it accepts, see `web/static/message.js`).
The helper reuses `web/static/crypto.js`, so its blobs are byte-for-byte what the
browser produces and render as ordinary chat messages.

Under the hood it `POST`s to `/api/messages?token=…` with `{"blob":"<ciphertext>"}`.
The server stores, broadcasts, and pushes it just like a WebSocket `msg` frame —
**it never sees the plaintext or the key.** Writing the encrypt step in another
language is ~15 lines (AES-256-GCM, random 12-byte IV, `base64url(iv||ct)`); keep
the key on the calling host, never on the server, and the "compromise the server,
get nothing" guarantee holds.

## Tests

```sh
go test ./...                 # backend: DB logic + HTTP handlers (httptest)
node test/crypto.test.mjs     # crypto.js end-to-end (Web Crypto, runs in Node)
```

The Go tests cover the invite lifecycle, admin auth, messages, push subscriptions,
group name, and the HTTP handlers (auth gating, invite/messages flow, group-name
injection + HTML-escaping). The JS test exercises the E2EE round-trip in `crypto.js`.
Browser/DOM end-to-end (chat UI, onboarding) isn't covered — add Playwright if the
UI grows.

## Layout

```
main.go            HTTP routing, handlers, admin bootstrap, //go:embed
db.go              SQLite: config, invites, messages (ciphertext only)
hub.go             WebSocket fan-out hub + message ingest
web/pages/*.html   chat / join / admin pages
web/static/*       crypto.js (Web Crypto), chat.js, join.js, admin.js, style.css
tools/lchat-post.mjs  CLI to post an encrypted message from a script (see above)
```

## Not in this first slice (candidates for next)

- Rate limiting / spam protection on message posting
- Key backup file export & nicer recovery UX
- Typing indicators, read state, message deletion
- Image/file sharing (encrypted)
- Per-message sender identity that survives a screen-name change
