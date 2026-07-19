# 🤖 The webhook bus — one stream in, many apps out

*"Just push my build status into the server. Then let me write one app in the
#eng chat that draws a dashboard, and another app I pop open with a slash
command that shows only the builds I care about."*

This document describes how that works. It is a **design, not a shipped
feature** — the follow-on to incoming webhooks (#610, `docs/webhooks.md`),
which ships today with a different, deliberately simpler model.

## The problem: delivery target IS app location

Today a webhook encrypts each event to **one thread's key** and an app folds
**one thread's log**, so the two must be the same thread. Two consequences fall
straight out of that coupling, and both are things people bump into:

1. **You must pick a thread when you create a webhook.** There is no "just send
   it to my space" — the plumbing needs a target because the key comes from it.
2. **A consumer app only sees events delivered where it lives.** An app in #eng
   cannot react to a webhook pointed at the space, or at #ops. Pointing every
   webhook at the space instead *sounds* tidier, but then no group-placed app
   can consume anything — the failure mode runs both ways.

What people expect instead is **publish/subscribe**: a webhook publishes to a
named topic; any app, anywhere — personal, group, or space — subscribes to that
topic and renders its own view. Location stops gating readership.

## The design in one paragraph

A **topic** is a lightweight, all-members channel: it owns an AES key stored
wrapped under the **instance key** (the `open_key` pattern the space thread
already uses), so any member can unwrap and read it, and the publishing webhook
holds that same topic key wrapped to its own pubkey — exactly as it holds one
thread key today. Events are stored as ciphertext plus an **opaque topic tag**:
`HMAC-SHA256(tagKey, topic)`, where `tagKey = HKDF(instanceKey,
"lchat-webhook-topic/v1")`. Every member can derive `tagKey` and so compute the
tag for any topic they know the name of; **the server never can**. Delivery is
by **subscription, not membership**: a client sends the tags it cares about and
the server routes matching events to it — so the socket carries what you asked
for, plus your threads, and nothing else.

## What the server learns (and doesn't)

The server's whole job is **opaque equality matching**. It stores
`{topic_tag, blob}` and routes on exact tag match.

It never learns:

- the **payload** — content stays E2EE under the topic key,
- the **topic name** — `payroll-alerts` is only ever an HMAC to the server,
- any **usable key** — `tagKey` derives from the instance key, which the server
  has never held.

It does learn, and this must be said plainly rather than implied away — **a
stable tag is pseudonymous, not private**:

- per-tag **volume and timing** ("tag `7f3a…` fires 400×/day, on the hour"),
- **which connections subscribe to which tags** — a subscription set is a
  fingerprint, and subscriber overlap exposes group structure,
- **co-occurrence** — tags that always fire together are probably one system.

So the tag removes the *labels* from the metadata graph while keeping the
*graph*. That is a real improvement on a cleartext namespace and a poor
imitation of privacy; the honest framing is "the server can route without
reading," not "the server knows nothing."

**Upgrade path if that graph ever matters:** epoch rotation — `tag =
HMAC(tagKey, topic ‖ epoch)` with, say, a daily epoch, so the server cannot link
across days. The cost is re-subscription churn and backfill having to walk
epochs, so it is documented here as a known option rather than built up front.

A useful property of the scheme: **the admin UI still shows real topic names**
(it holds the registry and the key), so nothing in the product becomes less
legible. Only someone reading the raw database or logs sees opacity — which is
exactly the threat model this codebase is built around.

## Why this needs no new trust in the sidecar

The hooks sidecar is strictly write-only and **must never hold the instance
key** (`docs/webhooks.md`). The bus preserves that without qualification:

- The sidecar is **not** given `tagKey`. The creating admin's browser computes
  the topic's tag **once**, at creation, and stores it as a constant string in
  the webhook's `def_blob`. The sidecar simply echoes that constant on every
  publish.
- The sidecar holds the **topic key** instead of a thread key — the same shape
  of capability it already has (one key, encrypt-only, one destination), just
  pointed at a topic rather than a chat.

Net change to the sidecar's power: **none**. It gains no new crypto and no new
reach; it publishes to one topic instead of one thread.

## A tag is not authentication

Any member can derive `tagKey` and so compute the tag for a topic whose name
they know — meaning a member *could* post rows carrying someone else's tag.
This is not a confidentiality break: without the topic key those rows do not
decrypt, and clients already drop what they cannot open. It is a noise/DoS
vector, not disclosure.

Authenticity stays exactly where it is today: the **topic key** (you cannot
produce readable content without it) plus the event's `uid` (the webhook's
roster identity). Tag match is routing, never trust. Anything that treats a tag
as provenance is a bug.

## Client model

- **Discovery** needs no new leak: topic names already live in the webhook
  registry's `meta_blob`, instance-key encrypted, which members already read. An
  app declaring `consumes: ["build-status"]` resolves that name to a tag
  locally.
- **Subscription** is the union of every mounted app's declared topics. The
  client computes their tags and sends them; on reconnect it re-sends (the
  subscription is per-connection state).
- **Backfill** is opt-in per topic — `GET /api/bus/<tag>?after=…` returns that
  topic's ciphertext history. Nothing pulls a topic you did not ask for, which
  is what keeps a seed from becoming the firehose the live path avoids.
- **Reading** is via a host API, `ctx.webhooks(topic)`, available to an app
  wherever it is mounted. Each app folds the shared stream into its own view —
  the #eng dashboard and a personal `/status` command are two renders of one
  source.
- **No wildcards.** A view that wants "everything" (the admin deliveries panel)
  enumerates known topics from the registry and subscribes per tag. Explicit
  beats magic, and it keeps the subscription set meaningful.

## Both models stay — the choice is privacy, not plumbing

The per-thread webhook does **not** go away, and the picker returns as a
*meaningful* choice rather than a plumbing requirement:

| | **Topic (bus)** | **Thread (today)** |
|---|---|---|
| Encrypted to | the topic key (wrapped under the instance key) | that thread's key |
| Who can read | every member who subscribes | only that thread's members |
| Delivered by | subscription | thread membership |
| Consumed by | any app, anywhere | apps living in that thread |
| Use it for | build status, monitoring, anything space-wide | payloads private to one chat |

The rule of thumb: **if only one chat should see it, target the thread.
Otherwise publish to a topic.**

## Known costs

- **Real server state**, not a client change: a topics table, an events table
  keyed by tag, per-connection subscription tracking, a publish path, a backfill
  endpoint.
- **Retention.** A chatty topic's log grows without bound. The server can trim
  by count or age (the rows are opaque), but that policy has to exist before a
  busy topic exists.
- **Topic naming/ownership.** Two admins both creating `build-status`: the
  proposal is find-or-create — the first creation mints the topic key, later
  webhooks for that name reuse it (mirroring the space thread's find-or-create)
  — which means a topic name is a *space-wide namespace*, and that needs saying
  in the UI.
- **No push.** Bus events do not push-notify. Nothing in the design forbids it,
  but it is not in the first cut.
- **Tag sizing.** 128 bits minimum, so collisions are a non-issue.

## The build, PR by PR

Each step is separately shippable and separately revertable; nothing before the
last one changes existing behaviour.

**PR 1 — tag derivation, both sides.** `tagKey` HKDF (`"lchat-webhook-topic/v1"`)
and `topicTag(name)` HMAC in `internal/e2ee` and `web/static/crypto.js`, plus
cross-implementation vectors proving Go and WebCrypto agree byte-for-byte (the
existing invite-derivation tests are the template). Pure addition, no callers.

**PR 2 — server: topics + bus storage.** Additive migrations: a topics table
(name-less — id, wrapped key blob, created_at) and a bus events table
(topic_tag, blob, created_at, indexed on tag). `POST /api/bus` (webhook-token
gated) and `GET /api/bus/<tag>?after=` (member gated). No delivery yet; tested
via httptest.

**PR 3 — WS subscription routing.** A `subscribe` control frame carrying tags;
per-connection subscription set in the hub; bus events fan out to subscribers
only, leaving thread fan-out untouched. The test that matters: a non-subscriber
receives **nothing**, so the firehose is provably closed.

**PR 4 — client bus store + `ctx.webhooks(topic)`.** Derive tags, subscribe on
connect and re-subscribe on reconnect, fold decrypted bus events into a
per-topic store, expose the read API and a live change hook. Pure helpers
Node-tested per the house rule.

**PR 5 — creation path.** The Webhooks app offers "a topic" or "this chat"; for
a topic the admin's browser find-or-creates the topic key, wraps it to the
webhook, computes the tag, and seals both into `def_blob`. The sidecar learns to
publish to `/api/bus` with its constant tag.

**PR 6 — prove it with two apps.** Convert `deploys` (group) and a personal
`/status` to consume `build-status` via `ctx.webhooks`, from different homes,
off one webhook. This is the acceptance test for the whole design: one stream
in, two unrelated apps reacting, a non-subscriber's socket quiet.

**PR 7 — retention + docs.** Trim policy, `docs/webhooks.md` cross-links, the
event-vector contract for bus events, and a changelog entry.

## Open questions

1. **Is pseudonymous routing good enough**, or is epoch rotation wanted in the
   first cut? (Cost: churn + epoch-walking backfill.)
2. **Topic ownership** — is find-or-create right, or should topics be
   admin-declared objects with their own management UI?
3. **Should bus events push?** Today's space-thread deliveries never do; a topic
   could, but it needs a notification story that isn't "every build buzzes every
   phone".
4. **Native parity.** iOS/Mac would need the same subscribe/fold path before a
   bus-backed app can claim cross-platform support; until then bus apps are
   web-only, which the "every feature ships to web *and* native" rule says must
   be a stated decision rather than an omission.
