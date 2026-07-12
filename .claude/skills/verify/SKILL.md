# 🤖 verify — drive the web app end-to-end against a local build

How to observe a web/chat change in a real browser, fast (no fixtures in the
repo; everything is provisioned over the real protocol).

## Build + run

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
