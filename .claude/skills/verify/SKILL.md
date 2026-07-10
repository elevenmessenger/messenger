# 🤖 verify — drive the web app end-to-end against a local build

How to observe a web/chat change in a real browser, fast (no fixtures in the
repo; everything is provisioned over the real protocol).

Two provisioning paths, pick by how you're driving the browser:

- **Live browser (`claude-in-chrome`)** — you can't inject `localStorage`
  before page scripts run, so use the **dev server sign-in link** below. It's
  one click ("Sign in" on the welcome card), not a full name-entry/onboarding
  flow.
- **Headless (Playwright)** — you *can* seed `localStorage` via
  `addInitScript` before the page ever loads, so use the **Node
  provisioning** section further down for a zero-click start.

## Live browser: sign in via the dev server (skip onboarding)

`tools/lchat-dev-up.mjs` (wrapped by `./tools/dev up` / `./tools/dev link`)
builds this checkout, runs it, and seeds a fully-joined "you" account plus a
group thread with a buddy — see `local-dev-server-script` project memory.
Don't hand-roll `go build` + env vars + a Node invite script for this; the
script already does it and persists the db/port across restarts.

```sh
node tools/lchat-dev-up.mjs &     # first run: builds, seeds "you" + Dev Buddy + group chat
node tools/dev link               # prints the invite URL (also printed by lchat-dev-up itself)
```

Navigate `claude-in-chrome` straight to that URL. `join.js` recognises it as
an add-device link (it carries your keypair) and shows a "Sign in" welcome
card — one click/tap and you land in the seeded group chat, no name entry, no
onboarding cards. Re-running `lchat-dev-up.mjs` later reuses the same db/port
(your browser session survives restarts) and just re-mints a fresh sign-in
link — `./tools/dev link` after a restart still works without re-seeding.

`Ctrl-C` stops the server but **keeps** the db + `.lchat-dev.json` config, so
the next `node tools/lchat-dev-up.mjs` picks up right where you left off. Use
`--clean` to wipe both and start over.

### If you actually want to verify onboarding itself

The fast path above deliberately *skips* onboarding — use it when the thing
you're testing is unrelated to first-run UI. When the change you're verifying
*is* the onboarding/welcome/setup flow, seed differently:

- **New-instance admin setup** (the "first person becomes admin, setup
  conversation with Eleven" flow): `node tools/lchat-dev-up.mjs --onboarding
  --clean`. This seeds no buddies/chats and mints an admin-granting **setup**
  invite — opening it shows the "setup" welcome card, and after the click you
  land in the real setup conversation (`payload.grants_admin` branch in
  `join.js`), exactly like a brand-new instance's first admin.
- **A brand-new member joining an existing space** (the "join" welcome card +
  chat-first name-ask flow, not admin setup): mint a *regular* invite against
  a running (non-onboarding) instance instead of using the seeded device
  link — `POST /api/admin/key-invites` with a `claim_hash` but no `wrapped`
  keypair (see the Node recipe below for the crypto calls), then open
  `/join/join#<fragment>` in the browser as a **fresh** session (new/private
  browser profile, or clear `localStorage` for that origin first — an
  existing session on the same origin gets the "adopt" branch instead of
  "join"). This exercises `join.js`'s chat-first flow: click "Join", Eleven
  asks your name in-chat.
- Either way, `--clean` before reseeding matters — reusing an existing
  `.lchat-dev.json` skips seeding entirely (`lchat-dev-up.mjs` just re-mints a
  link for the account that already exists), so a stale db won't show a fresh
  onboarding flow.

## Build + run (manual, no seeding)

```sh
go build -o /tmp/lchat .
LCHAT_ADMIN_TOKEN=verifytok LCHAT_DB=/tmp/verify.db ADDR=127.0.0.1:18711 /tmp/lchat &
```

## Provision a member + thread from Node (no UI clicking)

`web/static/crypto.js` runs under Node (`globalThis.crypto = webcrypto`):

1. `randomSecret()` → `deriveInvite(T)` → `{id, claimHash, claimSecret}`.
2. `POST /api/admin/key-invites` (Bearer admin) `{label, id, wrapped:"", claim_hash}`.
3. `POST /api/key-invite/{id}/claim` `{claim_secret}` → `{token}`.
4. `POST /api/pubkey` `{token, public_key}` (from `generateUserKeypair()`).
5. `GET /api/roster?token=` → **`{roster: [...]}`** — find yourself by `public_key`.
6. `generateKey()` → `{key, b64}`; `wrapThreadKey(b64, myPub)`;
   `POST /api/threads` `{token, kind:"group", name_blob: encrypt(key,{name}), members:[{user_id, wrapped}]}` — a group of one is valid and mounts the real chat engine (a `self` thread mounts a mini-app instead).

## Drive it in Chromium (Playwright)

Seed the session *before* page scripts run, then assert on the live DOM:

```js
await ctx.addInitScript(([sess, tid]) => {
  localStorage.setItem("lchat_session", JSON.stringify(sess)); // {token,name,userPub,userPriv}
  localStorage.setItem("lchat_active", tid);
}, [session, threadId]);
```

- Live selectors: `.chatapp-root .composer textarea`, `.chatapp-root .send-btn`,
  `.chatapp-root .composer input[type=file]`, `.chatapp-feed .msg`,
  `.composer-preview .preview-chip`. (The id-based `#feed`/`#text` skeleton is the
  retired classic chat — always empty.)
- Slow/failing uploads: `page.route("**/api/upload*", …)` with a delay or a 500 —
  perfect for in-flight-upload races.
- `alert()` paths: register `page.on("dialog", …)` or the page wedges.
- Test users render as "Someone" unless they publish encrypted labels — harmless.
- A known Playwright install lives at
  `~/.npm/_npx/e41f203b7505f1fb/node_modules/playwright/index.mjs`
  (browsers in `~/Library/Caches/ms-playwright`); `npx playwright` works too.

Worked example (provision + 14-assertion drive): the scripts from the
send-waits-for-upload verification — re-create from this recipe.

## ⚠️ Fixtures must never be a fresh space's first boot

The FIRST member to boot a fresh instance mints its shared instance key
(#785). A throwaway harness member doing that — then vanishing — orphans the
key: real members who join later stay keyless forever (invites break, names
don't decrypt). So when a canary will be handed to a person afterwards, let
THEM claim first; or reset the instance DB before handover; or check
`GET /api/instance-key` shows your fixture isn't the sole holder you're about
to destroy.
