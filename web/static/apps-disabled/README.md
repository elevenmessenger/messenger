# 🤖 apps-disabled/ — reference apps that DON'T ship

Apps in this folder are complete and tested but deliberately **not imported by
`shell.js`**, so they aren't part of the default client. They exist to exercise
the *installable*-app paths:

- **Admin custom app**: paste a file's source into the Admin console's custom
  apps section (PUT `/api/admin/apps/{name}`) and it loads for every member
  with full app privileges — `ctx.panel`, `ctx.host` doorways, the lot.
  Import paths here are written as `"../apps.js"` on purpose: custom apps are
  served from `/static/apps-custom/`, the same depth as this folder, so a file
  works unchanged in both places.
- **Member app** (App Studio / bot-built): expect a sandboxed subset — member
  apps run in an opaque-origin iframe with no network, no keys, and (today) no
  command-panel plumbing, so `gif.js` specifically can NOT run there by design.

Current residents:

- `gif.js` — `/gif` Giphy search in a command panel, posting the pick as an
  encrypted attachment. Needs the host's `gif` doorway (`hostBridge.gif` in
  `shell.js`) and the `*.giphy.com` CSP entry — both stay in the client, so an
  installed copy works. The native shells' `WebPanelCommands` allowlist no
  longer lists `/gif`; a Mac-side forward for *installed* panel commands is an
  open follow-up.
