# 🤖 App credentials: one key per space, asked once

The problem: an app that needs an API key shouldn't ask every member for one.
`/gif` is the worked example — it asks each person for their own free Giphy key
and keeps it in that device's `localStorage` — but the case that matters is the
one members *build*: "make me a weather app" is worthless if all twelve people
in the space have to go register for an OpenWeather key.

What we want: **the first person to use the app supplies the key; nobody in the
space is ever asked again.**

This document is the design. It splits the problem in two, because the two
halves have very different costs and only the first is a straight win.

## The split

| | what it is | difficulty |
|---|---|---|
| **The store** | a space-scoped credential: collected once, shared by the space, server-blind | tractable — genuinely missing, nothing in the trust model resists it |
| **The use-path** | letting a member-*built* app actually call the API | hard — the cage forbids it by construction; forced through the bot sidecar |

They are separable. The store stands on its own (compiled-in apps can use it
today). The use-path is where every open question lives, and it must not hold
the store hostage.

## What exists today

**A sealed-per-member credential store** (`connected.go:14-21`). A member seals a
token to *their own* public key; the server holds one opaque blob per
`(member, service)` and never reads it — "the same trust boundary as
`instance_keys`". Acquisition is `ctx.host.connected`: OAuth PKCE via the broker
(which holds the client secret), or paste-a-scoped-token. Both seal client-side
before the `PUT`.

**A grant model that already proves the hard part.** To *use* a credential,
`shell.js:4488-4527` seals `{service, token, exp}` to the **bot's** public key
for one operation; the sidecar opens it with its own private key, acts once, and
drops the token (`internal/bot/connect.go:20-24`). The external HTTP call happens
**in the sidecar, never the browser** — which is why the page CSP never needed
`api.github.com`.

> This is the load-bearing precedent: **a credential can be used by code that
> never sees it.** Everything below is a rearrangement of this idea.

**A declarative, fail-closed op registry** (`integrations/registry.go`). One JSON
manifest per service, embedded in the binary: a manifest is "the WHOLE of what an
integration can do — the one API host its ops may touch and the closed list of
operations". The executor's invariant (`integrations/exec.go:18-21`):

> The manifest is reviewed code; the args and token are member input… **A value
> can steer WHAT an op says, never WHERE it goes.**

**What does not exist:** any per-space credential store (`connected.go` is keyed
strictly `(userID, service)`), and any member-app access to a credential at any
scope.

## Part 1 — the store

One row per `(space, service)`: an opaque blob, plus the uid of whoever supplied
it and a timestamp for attribution. The acquisition flow is the existing
`connect.js` paste/OAuth surface, relabelled "for everyone in this space". First
launch asks; every later launch, by anyone, reads.

### The sealing target is the whole decision

This is the fork. The three options are **not** interchangeable, and the right
answer depends on what kind of value the key is.

| target | server sees it? | members see it? | usable from |
|---|---|---|---|
| **plaintext config** (like `group_name`) | **yes** | yes | browser + sidecar + native |
| **instance key** | no | **yes — every member's browser reads the raw token** | browser + sidecar |
| **bot's public key** | no | **no** | sidecar only |

The trap: a Giphy key is a *public client identifier* — exposure is harmless, so
"seal it under the instance key and disclose the sharing in the copy" is a fine
answer **for Giphy**. That reasoning does not survive contact with a real secret.
An instance-key-sealed OpenWeather or Stripe key is readable by every member's
browser; any one of them can lift it. The guide already says this out loud for
app state (`docs/building-member-apps.md:389`):

> a group-capable app has **no way to keep a secret from one member of the group**

So:

- **Public client identifiers** (Giphy) → instance key, with copy that says the
  key is shared with the space and used for everyone's searches. Cheap, works
  browser-side, no sidecar.
- **Real secrets** (everything else) → the **bot's** key. No member reads it; it
  is usable only through the grant path. This is both the stronger posture *and*
  the path the use-path is forced onto anyway — a clean convergence.

Sealing to the bot costs one thing worth stating: re-provisioning the sidecar's
identity orphans the credential, and someone re-enters it. That is the correct
trade for a value no member should hold.

## Part 2 — the use-path

A member app **cannot fetch**. Not "shouldn't" — cannot, walled twice:

- its own document is `default-src 'none'; … connect-src 'none'`
  (`memberapps.go:263`), with a **hash-pinned** `script-src` (a nonce would be
  readable by same-document JS and could bypass the host allowlist);
- the frame's `ctx` is built from scratch and has **no `host`**
  (`sandbox-frame.js:441-469`); the init message carries only
  `{source, manifest, threadId, me, theme, seed}` — no keys, no tokens
  (`sandbox.js:319-326`).

So an external-API member app is **forced** through the sidecar grant path. That
is a consequence of the cage, not a design choice — and it has a consequence the
product must own:

> **External-API member apps require a running, model-enabled bot sidecar. A
> space without one cannot run them.**

The shape, extending the existing seam rather than breaching a wall: the app
declares a service in its manifest; a new sanitized bridge RPC (a sibling of
`schedule` / `panel-open` in `sandbox.js`'s `onFrameMessage`) forwards
`{service, op, args}` to the host; the host mints the grant against the *space*
credential and routes to the sidecar; the frame gets back cleaned JSON. The token
never enters the frame. Both walls stand.

### The crux: an arbitrary app has no reviewed ops

`requestOp` routes to a **closed, reviewed** op list per service. A member-built
app that wants some API nobody has integrated has no manifest to name — and the
obvious escape hatch, a generic HTTP-proxy op, hands the app control of the URL
and body, which is precisely the exfiltration channel `exec.go`'s invariant
exists to deny. Grant that and the cage's guarantee ("the worst a hostile app can
do is corrupt its own pane") is gone.

**The way out, proposed:** the registry is *declarative JSON*, and its validator
is already exported and fails closed — `integrations.Parse(raw []byte)` +
`validate()`. The security property lives in `validate()`, **not** in being
embedded in the binary. So the registry can become **admin-extensible per space**
without weakening anything: an admin adds a service manifest (pinned host, named
ops, declared args, declared response projection), the same validator accepts or
rejects it, and `exec.go` enforces the host pin exactly as it does for embedded
manifests. A value still steers what an op says, never where it goes.

That moves the review step from "a PR to this repo" to "an admin of this space",
which is the same trust rung that already vets custom apps and sets the
space-install policy. It does **not** let a member point an app at an arbitrary
host — that remains impossible by construction, which is the point.

## `/gif` is the odd one out

Worth saying plainly, because it motivated this and then turns out to be
atypical: gif's fetch is **client-side** (browser → `*.giphy.com`, CSP-pinned at
`main.go:710`), not sidecar-side. It needs no grant, no sidecar, no op manifest.
It is a compiled-in trusted app reading a public client id.

So gif is fixed by **Part 1 alone**, at its cheapest setting: instance-key
sealed, disclosed in the copy. It is not the template for member apps — it is the
one case that doesn't need the hard half.

## The unlisted flag

Space is the right *place* for an app like gif — its data (the key) belongs to
the space, and its commands already work in every chat. But `places: ["space"]`
would drag it into the Apps catalogue, which is wrong for a command-only utility
that "acts where you type, lives nowhere".

A manifest flag — `unlisted: true` — keeps a space-placed app out of the
catalogue while leaving its routing intact. Two notes:

- **The widget bar needs no flag.** It only shows space-installed apps *with a
  `render`* (`docs/space-apps.md`), and gif has none — its `render` is the
  *panel's*, not the app's. The bar is already a non-issue.
- **Installation needs an answer.** `spaceAppsFor()` requires a `spaceapps.add`
  event before an app routes to the space thread (`apps.js:686`), and the
  space thread isn't minted until the first install. An unlisted app has no Add
  button, so it must either auto-install on first use or be treated as
  implicitly space-placed. This interacts with the admins-only install policy,
  which filters at read time — an auto-install by a member would go inert under
  that policy. **Open.**

## Scope

- **Web first, native follows** — consistent with how space apps shipped.
  `bootEmbed` never calls `loadSpaceThread`, so native would fall back to asking
  for a device-local key until wired. Both natives already seed `instanceKey`
  into the embed (`ios/LChat/FeedWebCache.swift:172`,
  `ios/LChatMac/CommandPanelWebView.swift:51`), so the path is short.
- **Part 1 is shippable alone**, and gif is its proof.
- **Part 2 depends on the sidecar** and carries the registry question above.

## Open questions

1. **Install gesture for unlisted space apps** (above) — auto-install vs implicit
   placement, and how either sits with the admins-only policy.
2. **Who may supply a space credential?** The consent answer differs by sealing
   target: an instance-key-sealed public id is fine for any member to set with
   disclosure; a bot-key-sealed secret probably wants the admins-only rung, since
   nobody can audit a value they cannot read.
3. **Admin-extensible registry** — is moving the review rung from repo to admin
   acceptable? It is the crux of Part 2 and the one genuinely new trust claim
   here.
4. **Rate-limit attribution.** A shared key means one member's quota (or bill)
   serves the space. Disclosure covers Giphy; a metered API deserves more.
