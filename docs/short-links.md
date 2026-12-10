# 🤖 Short invite links

Invites to spaces hosted at `<label>.11ch.at` are shared from the bare apex:

```
before  https://cnz.11ch.at/join/join#e1.Kp3xR9vQ2mWb7nLc4tYh8A~Ada%20Lovelace~k3m7p2qx4f
after   https://11ch.at/cnz#e1.Kp3xR9vQ2mWb7nLc4tYh8A
```

(Fake values.) That's 44 characters instead of about 85, and with the scheme
dropped, as most apps display it, it reads `11ch.at/cnz#e1.Kp3x…`. The space's
own subdomain still shows in the address bar once you're inside the space.
This page covers the format, the reasoning behind it, and how it rolls out.

## The format

`https://<apex>/<label>#<fragment>`

- **`<apex>`** is one of a compiled-in list: `11ch.at` (production) and
  `dev.11ch.at` (the dev mesh). It's never configured and never comes from a
  server (see *Security*).
- **`<label>`** is the space's subdomain label, the sqid the provisioner
  mints (`internal/cloud/cloud.go`): lowercase base36, 3–32 characters. Only spaces whose
  host is exactly `<label>.<apex>` get a short form. Custom domains,
  hyphenated canaries (`test-foo.11ch.at`) and regional dev hosts keep their
  long links.
- **`<fragment>`** uses the same `e1.` grammar as long links
  (`web/static/invite.js`). The short form requires the `e1.` prefix, because
  that fingerprint is how the apps tell a short invite apart from any other
  apex URL.

The shape is pinned by `test/invite-links.vectors.json`. Four implementations
read that file: `web/static/invite.js` (`test/invite.test.mjs`),
`LChatCore/InviteLink.swift` (`InviteLinkVectorTests`), `internal/links/short.go` plus
the redirector (`shortlinks_test.go`), and `internal/client` (the `eleven`
CLI). If one of them drifts, its test fails.

### Versioning

Old links keep working forever. Every parser still accepts every long shape
(`/join/<anything>#e1.<T>…`, the bare-`T` setup links, the 1-, 2- and 3-slot
fragments). The short form is a new URL wrapper around the unchanged `e1`
fragment, so a page that receives it after the redirect reads it exactly like
a long link. A future fragment change gets a new prefix (`e2.`). A future URL
shape can use the apex's two-segment paths (`/<label>/<x>`), which are
reserved: today they're refused everywhere.

## What got shorter, and why each cut is sound

1. **No `/join/join` and no subdomain.** The apex redirector rebuilds them,
   so they cost nothing to drop.
2. **No server lookup id in the path.** Paul's first sketch was
   `11ch.at/<space>/<id>`. The invite's lookup id is *already* derived from
   the secret: `id = HKDF(T, "lchat-invite-id")` (`crypto.js deriveInvite`).
   A path id would add characters and do no work, and it would put an
   invite-specific value in the path, where the redirector and access logs
   would see it. The shortest secure link is therefore `/<space>#<secret>`.
3. **No name or branding key in the fragment for DM invites.** These two
   hints now ride the invite's **sealed payload** as well
   (`shell.js dmInvitePayload`). That payload is AES-GCM under
   `HKDF(T, "lchat-invite-wrap")`, stored on the server as ciphertext and
   handed out only to someone who already has the id derived from `T`.
   `join.js` (and the native claim) fill a bare fragment's gaps from it. This
   is as secure as carrying the hints in the fragment: whoever holds `T` gets
   both either way, and the server holds only ciphertext either way. It's
   slightly more private, because the invitee's name no longer sits in plain
   text in every place the link is pasted. The branding key can't be
   *derived* from `T`: it's one instance-wide secret, while `T` is random per
   invite. Wrapping it under `T` is the derivation-shaped equivalent.
   - **Long links keep the hints in the fragment as well.** An app that
     predates this change only knows to look there.
   - **Invites with no payload keep fragment hints even when short.** That
     covers admin-console person invites and admin-granting invites. They
     have no wrapped payload, and adding one would trip native claimers that
     treat any payload without `priv`/`threadKey` as corrupt. So they look
     like `11ch.at/cnz#e1.<T>~Ada~<b>`.

What did **not** get shorter:

- **The secret.** It stays 128 bits (22 base64url characters). The id, wrap
  key, claim secret and bind key all derive from it. Shortening it would
  weaken every one of them.
- **Add-device links stay long on purpose** (`adddevice.js`). Their secret
  unwraps the member's entire identity. They travel by QR code or password
  manager, not by chat, so routing them through one more service
  (see *Security*) isn't worth the characters it saves.
- **Agent invites stay long.** They're pasted into a sidecar's config, never
  shared with a person.
- **Provisioner setup links stay long.** Home and the native create-a-space
  flow consume `setup_link` programmatically (`home.js` rewrites
  `/join/setup#`). `lchat setup-invite`, whose output a person copies by
  hand, prints the short form when it's live.

## How a short link resolves

- **In a browser:** `GET https://11ch.at/cnz` returns
  `302 Location: https://cnz.11ch.at/join/join` (`internal/links/links.go
  serveShortInviteRedirect`). `Location` carries no fragment, so the browser
  re-attaches the link's own fragment (RFC 9110 §10.2.2). This is the same
  mechanism `/l/<host>` permalinks rely on. The secret therefore never
  reaches the redirector or the instance. The join page, the sign-in-first
  round trip (join → home → back to `/join/join?su=…`) and "Open in the app"
  all run on the space's own origin, exactly as before.
- **In the apps:** the apex AASA (`serveLinkAASA`) lists both apps for
  `{"/": "/*", "#": "e1.*"}`. A tap therefore opens the app, and
  `parseJoinLink` expands the link **locally**. The redirector is never
  contacted, and the existing confirm sheets pre-fill as before. One details
  entry per app id, because iOS honours only the first entry naming an id.
- **Bad paths:** a single path segment that can't be a label (`/CNZ`, `/ab`,
  `/favicon.ico`) gets a static, non-echoing "This link doesn't lead
  anywhere" page with a 404. A well-formed label with no space behind it gets
  the router's usual unknown-host answer at `<label>.11ch.at`. There's
  deliberately no live-check like `/l/<host>`'s: the target is always inside
  our own domain, and probing would report a hibernated space dead while it
  wakes.

## Security

- **Nothing secret in the path or query.** The path carries only the space
  label, which is already public in DNS and the address bar.
- **Not an open redirect.** The redirect target is *built*, never looked up
  or copied: one label matching `^[0-9a-z]{3,32}$`, then `.`, then the host
  the request arrived on. A browser following an `11ch.at` link always sends
  `Host: 11ch.at`.
- **Clients never take the short form from a server.** `/api/group` reports
  only `short_links: true|false`. Clients derive the short base from their
  own origin and the compiled apex list. The worst a compromised instance can
  do with the flag is choose between two links that both lead back to itself.
  If the server supplied the base instead, a compromised server could have
  pointed native-minted links, and the secret the browser carries along, at a
  domain it controls.
- **The one new party is the apex redirector.** In a browser, a compromised
  redirector could send a short link somewhere else, and the browser would
  carry the fragment there. That's the same trust a browser already places in
  the instance that serves `join.js`, and the redirector runs in the same
  trust domain: the same `lchat` binary, operated by the same people, on a
  fleet box that already terminates TLS for `*.11ch.at`. Native taps never
  touch it. This is the reason add-device links (a whole identity) stay long.
- **Online guessing stays infeasible.** Claiming still needs `T` (128 bits),
  and invite lookups are by `HKDF(T)`, exactly as before.

## Rollout: the apex decides

Instances only tell clients to mint short links once the apex actually serves
them. `internal/links/short.go` probes `https://<apex>/.well-known/eleven-links` and
gets back `{"invites":1}`, which only a links service carrying this code
returns. Redirects aren't followed, so an older links service's marketing
bounce reads as "not live". A live answer is cached for an hour, a dead one
for five minutes. Only the very first check per process waits for the probe
(at most 2 s), and later checks refresh in the background. So:

- **Dev mesh:** `dev.11ch.at` already runs `lchat links run`. Once it carries
  this build, dev spaces start minting short links on their own.
- **Production:** the `11ch.at` apex isn't declared yet (the router has no
  route for it today). Until it is, production keeps minting long links,
  which keep working. Declaring it is the existing verb,
  `lchat bootstrap --links-apex 11ch.at` (see the planet-scale guide, *Processes*).
  **Do it only after an iOS and Mac release that parses short links is out.**
  Once the apex AASA is live, a tap on a short link opens whatever app is
  installed, and an older build can't read the link, so it opens and does
  nothing.
- **Kill switch:** stop the links service on the apex. Instances fall back to
  long links within the hour, and links already shared keep working through
  the apps' local expansion, though not in browsers.

## Not covered yet

- **Open join links** (`docs/open-join-links.md`, `#l=<L>`): their client
  half isn't built. Their links could ride the same short form, but `#l=`
  collides with the permalink fragment, so they'd need an `e1`-style prefix
  first.
- **Self-hosted short domains.** The apex list is compiled in on purpose.
  Adding a domain means a PR that touches all four implementations and the
  vector file.
