# 🤖 Integrations — a suite of connected services, from one worked example

Status: **prototype** (branch `integrations`, built on the member-bots
branch). Generalises the DNSimple proof (`docs/connected-services.md`) into a
catalog anyone can extend: Stripe, GitHub, HubSpot and friends as installable
integrations, with read/write permissions scoped per grant — and therefore per
bot — and every operation available to bots as a tool behind the same consent
chips the rest of the platform uses.

## The shape: manifests are the palette

Everything hangs off one idea, borrowed from bot recipes: **an integration is
data, not code**. A service ships as a JSON manifest
(`integrations/registry/`) declaring its auth, the ONE API host its
operations may touch, and a closed list of operations — each `read` or
`write`, writes each carrying the confirmation sentence a person taps before
it runs. The generic executor (`integrations/exec.go`) can only do what a
manifest spells; per-service Go code (the old `dnsimple.go`) stops being the
growth path.

What each party holds is unchanged from the DNSimple design:

| Party | Holds |
|---|---|
| Messenger server | opaque sealed credential blobs, as ever — nothing new |
| Connect broker | OAuth client secrets (one per OAuth-app service) + now the public registry (`GET /registry`) |
| Member's client | the credential in the clear only with the member present; seals scoped grants to bots |
| Bot sidecar | a grant in the clear during its window; the manifest-pinned executor |

## Read/write, per bot

A grant sealed to a bot now carries `access: "read" | "write"` alongside the
token and expiry. Because a grant is sealed to exactly one bot's public key,
**access is per-bot by construction**: seal Eleven a write grant for DNSimple
and your reporting bot a read-only one, and the executor enforces the
difference — a read grant cannot run a write op, whatever the model asks for.
Least privilege stacks in three layers:

1. **The token itself** — mint scoped PATs (GitHub fine-grained, Stripe
   restricted keys, DNSimple domain-scoped); the manifest's `pat_help` points
   at each service's scoping page.
2. **The grant** — read/write + expiry, sealed per bot.
3. **The tap** — every write op renders its `confirm` line as a consent chip
   ("Register blip.com? This buys the domain and costs real money."); nothing
   irreversible runs from model output alone.

## Bots use connections as tools

Interactive: *"@eleven go and register blip.com"* → Eleven's brain proposes a
`service_op` chip rendered from the manifest's confirm template → the tap
seals a one-shot write grant and posts the `connect.op` → the sidecar executor
runs it → the result lands in place. Reads work the same minus the drama (the
chip is just "Check blip.com").

Standing (designed, deliberately not in this prototype): a member-bot charter
gains `connections: [{service, access}]` — shown on the creation consent card
like sources are today — and at approval the client seals a standing grant to
the new bot, renewed by presence like the DNSimple autonomous-window design.
Task runs then expose the granted services' READ ops as model tools; writes
stay interactive-only until there's a reviewed answer for unattended spending.

## The external registry repo

The registry directory is destined to be its own public repository
(`elevenmessenger/integrations`) — the audit surface for what integrations can
do, growable by PR without touching this codebase. The pipeline:

1. **Author** a manifest (PR to the registry repo; review = reading the ops).
2. **OAuth services**: register the OAuth app once, secret into the connect
   broker's config — the same one-place-holds-the-secret move as the push
   relay's `.p8`. PAT-only services need nothing beyond the manifest.
3. **Serve**: the broker embeds the registry and serves `GET /registry`
   (index + manifests) to every instance's web client; sidecars embed a
   snapshot at build time (single-binary ethos) — the broker copy lets the
   *catalog UI* grow between deploys, while *execution* trusts only the
   reviewed, embedded snapshot it shipped with. Repo split + a broker
   sync-from-repo job are the ship-time steps (creating the GitHub repo is
   deliberately a human act).

## What the prototype builds

1. `integrations/registry/` — schema + README + four manifests (DNSimple,
   GitHub, Stripe, HubSpot; ~3 ops each, reads and confirmed writes).
2. `integrations` Go package — fail-closed loader + the pinned executor
   (arg validation, path/query escaping, JSON/form bodies, host pinning,
   response caps), embedded into the binary.
3. Sidecar `connect.op` v2 — any manifest op, grant-scope enforcement
   (read/write, expiry, service match); the legacy DNSimple `list` path is
   untouched.
4. The interactive flow — the brain's `service_op` tool → whitelisted consent
   chip → the client seals the scoped one-shot grant and round-trips the op →
   result in place.
5. Broker `GET /registry` + the web catalog (connect a service by pasting a
   scoped PAT, per `pat_help`; OAuth rides the existing broker flow where an
   app exists).

Out of scope here, called out honestly: standing charter connections (above),
OAuth apps for the three new services (manifests mark `pat` until each app is
registered in the broker), Disconnect-revokes-provider-side, and native
catalog UI.
