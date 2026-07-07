# 🤖 Member apps: LLM-built, member-deployed, sandboxed

Members can ask a bot for an app in plain chat — "build me a habit tracker" —
and a minute later launch it from the Apps menu. This document is the design:
what runs where, what the server can see, and why untrusted code can't touch
anything that matters. The authoring rules live in
`docs/building-member-apps.md` (served at `/api/member-app-guide`); the
mini-app platform itself in `web/static/apps/README.md`.

## Two trust tiers

| | custom apps (existing) | member apps (this doc) |
|---|---|---|
| who ships it | the instance **admin** | any **member** (usually via a bot) |
| what it is | CODE the admin vetted | USER CONTENT |
| stored as | plaintext JS (`custom_apps`) | instance-key-encrypted blob (`member_apps`) |
| served as | an executable ES module | never — the server can't even read it |
| runs | in the page, full trust | in an opaque-origin sandboxed iframe |
| install gate | admin token | member token; author-only overwrite |
| moderation | admin delete | author or admin delete |

The existing tier is unchanged. The new tier exists because "anyone can add
code" and "code runs with access to everything a device can decrypt" cannot
coexist — so member apps get a cage instead of a vetting step.

## The loop, end to end

1. **Ask.** A member tells a model-enabled bot what they want. The bot's
   system prompt teaches it to interview briefly, then call its `create_app`
   tool with a name/title/glyph/spec (`internal/bot/brain.go`).
2. **Build.** The sidecar runs a dedicated generation call against the
   instance's own authoring guide (fetched from `/api/member-app-guide`, so
   bot and server can never disagree), then statically validates the module —
   allowed imports only, no network/storage APIs, one `defineApp`, namespaced
   event types — and regenerates on failure (`internal/bot/appbuild.go`).
   This validation is a *quality* gate; the sandbox below is the security
   boundary.
3. **Deploy.** The bot — an ordinary E2EE member holding its own wrapped copy
   of the instance key — encrypts `{ source, manifest }` under that key and
   `PUT`s the blob to `/api/member-apps/{id}` with its member token
   (`memberapps.go`). The id is random; the server learns nothing but
   (id, author, size, time). `apps_changed` broadcasts and clients reload.
4. **Launch.** At boot the client fetches the list, decrypts each blob with
   the instance key, validates the manifest, and registers a **proxy app**
   through the ordinary `defineApp` (`web/static/sandbox.js`) — so the app
   appears in New chat's Apps list, gets its own personal thread, folds
   events, and snapshots exactly like a built-in. Opening it mounts the
   sandbox frame; the member sees their custom UI full-pane in the shell.

## The sandbox

The proxy's `render` mounts:

```
<iframe src="/app-sandbox" sandbox="allow-scripts">
```

- **Opaque origin.** `sandbox` without `allow-same-origin` gives the document
  a null origin: no cookies, no localStorage/IndexedDB of the instance
  origin (where the session token and private key live), no DOM access to
  the parent page, no popups, no top navigation.
- **Own CSP, not the page's.** `/app-sandbox` is a real page (memberapps.go)
  served with `default-src 'none'; connect-src 'none'; script-src
  'nonce-…' 'unsafe-eval'; img-src data: blob:; style-src 'unsafe-inline';
  frame-src 'none'; form-action 'none'`. No fetch/XHR/WebSocket/beacon to
  anywhere — including our own server — and no way to inject a `<script src>`
  even same-origin (nonce), so app code can't smuggle data into request
  paths. (A `srcdoc` frame would have *inherited* the chat page's CSP; a real
  page carries its own.)
- **One trusted script.** The page inlines `web/static/sandbox-frame.js`
  under the nonce. It receives `{ source, manifest, seed, me, theme }` over
  the bridge, rewrites the module's imports into an SDK shim
  (`transformModuleSource`), evals it (`'unsafe-eval'` is scoped to this
  caged document), folds events with the app's real reducer, renders into
  the frame's own DOM, and reports state back.
- **The bridge is the only doorway.** A `MessageChannel` established after a
  `ready` handshake (host verifies `e.source` is its iframe and
  `e.origin === "null"`; frame verifies init comes from `window.parent` with
  a real — non-null — origin, so one sandboxed app can't initialise a
  sibling). Everything a frame sends is validated host-side
  (`web/static/sandbox.js`):
  - **emit/schedule/ephemeral** — the event must be one of the app's own
    manifest types (all prefixed `<name>.`), deep-cleaned to plain JSON (no
    `__proto__`/`constructor` keys, depth- and size-capped), transport
    fields (`name`/`ts`/`uid`) stripped, `notice` clamped to plain strings
    with action chips removed, and rate-limited. A member app can never
    spoof `chat.*`, another app's events, or a plain chat message.
  - **state** — size-capped, JSON-normalized, installed only through
    `installMemberAppState` (apps.js), which is gated on the proxy marker.

What's inside the frame when it runs: the app's source, **its own thread's**
decrypted events and folded state, the member's uid/screen name, and the
theme variables. What is never inside: keys, tokens, other threads, the
roster, message content from anywhere else. The worst a malicious member app
can do is lie about or destroy *its own* state — the same power its reducer
always had.

Known residual channels, accepted and bounded: the frame can navigate itself
(a one-shot, user-visible exfil of data it already holds — low value since
the frame only ever holds that app's own thread); `postMessage` spam between
sibling frames (validated away). Neither touches the E2EE core.

## State: `{ v, vUpTo, pend }`

The host never runs the untrusted reducer, but the framework's snapshot
machinery needs *some* fold. The proxy's fold is a trusted generic queue:

- every wire event of the app's types appends `{ e, meta }` to `pend`
  (bounded; overflow drops oldest and flags `lost`);
- the frame folds those events with the real reducer and reports
  `{ state, upTo }`; the host swaps that in as `v`/`vUpTo` and trims `pend`.

At every moment `v + pend` *is* the fold at the thread's horizon — the swap
is horizon-neutral — so `takeSnapshot`/`seedThread` persist and restore
sandboxed state through the standard encrypted `thread_state` path, and a
closed app still accumulates events safely (they queue in `pend`, fold on
next open). Scheduled events and `notice` pushes ride the normal wire paths
untouched.

## Server surface (`memberapps.go`)

| route | gate | notes |
|---|---|---|
| `GET /api/member-apps` | member token | blobs included (only clients can decrypt) |
| `PUT /api/member-apps/{id}` | member token | new id: any member (cap 200); existing: author only |
| `DELETE /api/member-apps/{id}` | author or admin | admin = moderation without readability |
| `GET /app-sandbox` | none (static runtime) | the caged frame document |
| `GET /api/member-app-guide` | none | the authoring guide the bot builds against |

Ownership: the server's author is whoever deployed (the bot, for bot-built
apps). The *requester* is recorded inside the encrypted manifest (`owner`),
and the bot refuses to update an app for anyone but its requester — the gate
lives where the plaintext lives.

## Native

Member apps ride the web shell, so the embedded webview (iOS/Mac render one
thread per webview) runs them without native code: `bootEmbed` registers the
proxies before rendering. A native Apps launcher entry is follow-up work;
until then an app thread created on the web appears in the native thread
list like any thread.

## Follow-ups (deliberately out of scope)

- Slash commands / messageAction / companion chat view for sandboxed apps —
  each needs a bridge design of its own.
- `format.js` helpers inside the sandbox SDK.
- Shared-scope (group) member apps — the cage generalises; the surface
  (panel-above-feed) and abuse story need thought first.
- An admin-console list of member apps (delete works via API today).
- A member-facing "remove this app" affordance beyond asking the bot.
