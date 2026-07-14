# 🤖 Carlos — the framework inside Eleven

> **Status: decided, not started.** Carlos is the working name for the
> framework we intend to extract from this codebase — a framework for
> building 11-factor apps (11factor.org). **The decision (Paul, 2026-07-14):
> extraction begins only once Eleven is more-or-less feature-complete for
> v1.** Until that gate, this document is the plan of record; the only Carlos
> work that happens sooner is the Phase 0 seam-hygiene listed below, which is
> ordinary Eleven engineering we'd want anyway. Nothing in here is a public
> commitment — don't reference Carlos in user-facing copy or the website
> until Phase 2.

## What Carlos is

A modern, AI-built, throwaway-to-planet-scale application framework: the
event-stream substrate, client fold framework, E2EE toolkit, fleet machinery,
and thin blind services that Eleven runs on, packaged so someone else can run
`carlos init` → `carlos deploy` and get what we have — a ~€7/month box
serving ~40 tenants, cloud and self-hosted at parity, hibernating to zero,
with a designed (not yet fully built) path to planetary scale.

It is also the reference implementation of the Eleven Factors — the same
relationship 12factor.net had to Heroku. 11factor.org stays the manifesto;
Carlos is the code that proves the factors are practicable. That includes
the movement half: full transparency around AI-generated software (the 🤖
markers, the GAI Licence, the public carbon/prompt/access ledgers) and
building software that outlives AI and stays fully accessible to humans.

## The thesis (and its honest limits)

**Every app whose server can be blind is a fold over an encrypted event
log.** Not "all web apps are event streams" — that claim doesn't survive
contact with server-side search, ML ranking, high-contention ledgers, or
datasets too big to ship to a client. The defensible claim is narrower and
stronger: E2EE *forces* the event-stream shape (the server can't compute
over plaintext, so all merge/derive logic runs client-side anyway), and the
class of apps that fit — collaboration over shared documents and feeds:
chat, tasks, planning, CRM-lite, communities, journals — is enormous.

Server-blindness is also where the economics come from. A warm instance is
20–28 MB RSS and a hibernated one is zero *because the server has almost
nothing to do*. The cost and carbon multipliers aren't a separate feature;
they're a consequence of the crypto rule.

## What the codebase already proves (survey, 2026-07-14)

A four-way seam survey of the repo found that Carlos already exists here
unnamed — the extraction is de-duplication and packaging, not invention.
Highlights, by layer:

**Server core** (~27k LOC non-test Go in root `package main`). The substrate
is content-agnostic today: the opaque event log (`messages` =
id/ts/blob/author_hash), the server-blind wrapped-key store
(`thread_keys`/`instance_keys`), the blob store, membership-scoped WebSocket
fan-out (`hub.go`), the future-event scheduler + versioned per-thread state
(`miniapps.go`), and the tamper-evidence chain (`event_journal` +
`checkpoints`). Of the ~38 tables in `db.go`, roughly half are substrate and
half are chat product. What is *not* separated is packaging and policy: one
flat package, one 5k-line `db.go`, and chat policy fused into the generic
paths (edit window and closed-DM refusal in the hub, mute/block suppression
in push, `clearThreadHidden` inside `insertMessage`).

**Fleet machinery** (~10.6k LOC core). The most extractable layer. The
router is a generic host→unix-socket proxy with autocert/wildcard TLS whose
only hard product dependency is stripping one bot header. The versioned
side-by-side deploys, Ed25519-signed release channels, and box self-updater
are entirely generic. The hibernation engine (embedded Litestream + S3
lease) already sits behind interface seams. The provisioner's
privileged/unprivileged split (cloud ↔ controld) is a reusable architecture.
Product bleeds in through ~6 concentrated couplings — the reaper reading the
chat schema, bot-sidecar co-spawn, the setup-invite mint, messenger env
columns on `Route`, entitlement vocabulary, hardcoded `lchat` paths/units —
each a plugin hook waiting to be cut, not a tangle.

**Client framework.** `apps.js` is a real application framework (folds,
commands, panels, snapshots, ephemeral presence, incremental render) with
~28 apps on it — and chat itself is one of them (`apps/chat.js`,
`scope:"system"`): the product is already a tenant of its own platform.
`crypto.js` and `store.js` are near-standalone toolkits (the only lchat-ness
is HKDF domain-separation strings and DB names). The member-app sandbox
(`sandbox.js`/`sandbox-frame.js`) is a general-purpose untrusted-plugin
runtime. The coupling monolith is `shell.js` (~12k LOC, roughly 40–45%
framework host, the rest messenger UI) — the in-flight modularisation is
Carlos Phase 0 under another name.

**The siblings.** `push/`, `home/`, and `broker/` are standalone binaries
that *comment their own duplication* ("copied from home/main.go", "copied
from push/main.go" — the same `serve`/rate-limiter/security-headers/
admin-token/token-DB scaffolding three times over). They embody Factor XI
(centralised infrastructure is glue: thin, blind, replaceable). The home
vault's core — anonymous passkey-gated padded-blob store with
ceremony-gated membership changes and a pluggable SQLite/S3 store — is
app-neutral already.

**The secret weapon: the event vectors.** `test/event-vectors/*.json` drive
both the JS reducers and the Swift twins — cross-platform spec-as-tests. "An
app is a vector file plus fold handlers per platform" is a contract that is
simultaneously AI-legible and human-legible, and no mainstream framework has
it. It is arguably Carlos's most original export.

## The shape

Seven packages, every one already backed by running code (~35–45k LOC total
across Go/JS/Swift once carved):

| Package | Contents | Lives today in |
|---|---|---|
| `carlos/crypto` | keypairs, ECIES wrap, seal, invites, key transparency (JS + Swift + Go, vector-pinned) | `crypto.js`, `Crypto.swift`, `internal/e2ee` |
| `carlos/server` | event log, wrapped-key store, blobs, fan-out, scheduler, thread-state, tamper chain, invites/devices — policy behind hooks | the substrate half of root `package main` |
| `carlos/apps` | `defineApp`, folds, commands, panels, snapshots, the sandbox, the event-vector harness | `apps.js`, `sandbox*.js`, `store.js`, host slice of `shell.js` |
| `carlos/fleet` | router, signed release channels + self-update, hibernation, provisioner, tunnel/relay | router/activator/controld/cloud/versions/updater |
| `carlos/glue` | push relay, home vault, OAuth broker + the shared service scaffolding they currently copy-paste | `push/`, `home/`, `broker/`, `internal/apns` |
| `carlos/native` | models, fold engines, schema/flow engines, socket/API client | the framework half of `ios/LChatCore` |
| `carlos` CLI | `carlos init/dev/deploy/add-tenant/publish` | `tools/dev`, `lchat` subcommands, `deploy/`, `infra/` |

Beyond the obvious, Carlos also ships things frameworks don't usually have,
because the movement is part of the product: the event-vector contract
mechanism itself, the untrusted-app sandbox, the bot/agent sidecar trust
model (an E2EE member on operator hardware — the disclosed exception, per
`docs/bots.md`), identity (passkeys + device linking + invite bootstrap),
and the transparency artifacts as first-class features — carbon ledger,
prompt registry, access ledger, AI-authorship markers.

## The plan

**Phase 0 — harden the seams in-repo (allowed now, no gate).** No new repo,
no behaviour change; each item is a small PR that improves Eleven whether or
not Carlos ever ships:

- Continue the `shell.js` modularisation (already in flight).
- Pull substrate tables/queries out of `db.go` into internal packages;
  introduce the substrate/product boundary inside the codebase.
- Parameterize the `"lchat-*"` HKDF domain-separation strings behind named
  constants (web + Swift twins in the same PR, vectors green).
- Turn the ~6 fleet couplings into hooks: pluggable reaper abandoned-tenant
  probe, sidecar lifecycle hook, opaque env blob on `Route`, setup-invite as
  a creation callback.
- De-duplicate the sibling scaffolding (`serve`, rate limiter, security
  headers, admin-token gate, token DB) into one shared package; package the
  broker for deployment like push/home.
- Keep new code on the right side of the line: policy behind hooks, generic
  parts generic, no messenger imports in framework files.

**Phase 1 — the second app (the gate: Eleven ≈ feature-complete for v1).**
Frameworks extracted from a single app fossilize that app's assumptions;
Rails worked because Basecamp's patterns were proven under pressure first.
So before any split: build app #2 — decidedly not a messenger (a project
tracker, a booking tool, a family planner) — on the *internal* packages.
Where the abstraction bends, fix it; where app #2 needs nothing new, that
code is Carlos. The `eleven` CLI and the home vault are partial proofs, but
neither exercises the apps framework the way an outsider would.

**Phase 2 — split and publish.** Decide the distribution model deliberately.
Leaning: a **vendored/generator model** for the client layer (`carlos init`
scaffolds code you own and can read in one sitting — consistent with
no-build-step and built-to-outlive-AI) with the Go server and fleet layers
as normal Go modules. Vendoring also caps the framework-maintainer support
burden.

**Phase 3 — the CLI and the movement site.** `carlos init` → `carlos
deploy` onto a cheap box; 11factor.org gains Carlos as the factors' running
proof. The €7/month/40-tenant story is live today (measured: ~23 MB RSS per
warm instance, hibernated = 0, whole fleet ~550 MB RAM); "scales to 8
billion" keeps its honest badge — designed, partially built (mesh/HRW
placement) — until it isn't.

## Risk register (write these in the docs, not under the rug)

1. **The one-app trap.** Addressed by the Phase 1 gate. Don't skip it, even
   under enthusiasm.
2. **The GAI Licence is a strategic fork.** Condition 2 (share-alike on
   Distribution) would make apps *distributed* on Carlos open-source-under-
   GAI; SaaS/self-host use owes nothing. Movement-coherent and
   adoption-limiting in the way GPL was. A deliberate decision to make at
   Phase 2, not a default to inherit.
3. **"True multi-platform" is currently 3 of 6** (web, iOS, Mac). The event
   vectors are exactly how Android/Windows/Linux get added, but the claim
   keeps its honest badge until then.
4. **Two hand-written fold engines per app** (JS + Swift, vectors as the
   drift gate) is a real ongoing tax every Carlos consumer inherits. Say so
   plainly in the docs.
5. **Claims discipline.** 20×/30× cost/carbon are measured/modelled for this
   class of app against a Rails-on-K8s baseline (`docs/comparison-carbon.md`)
   — always cite the class and the baseline. "100× faster to ship" is an
   anecdote about one AI-assisted team, not a framework property; don't
   print it as one. And never use the phrase "military-grade": what we have
   is real and better described — E2EE with key transparency,
   tamper-evident journals, signed checkpoints, signed release channels with
   bake windows, cross-platform crypto vectors. What earns the trust word is
   an external audit and a published protocol model; until then, describe,
   don't grade.
6. **Prior art** (as of 2026-07): nearest neighbours are the local-first
   E2EE sync frameworks (Jazz, ElectricSQL, the Automerge lineage), the
   single-binary BaaS (PocketBase — the encouraging precedent), and
   Sandstorm (the cautionary one: brilliant self-host multi-tenant platform,
   commercially dead). Nobody combines E2EE-first + single-binary
   self-host/cloud parity + fleet-scale operations + the transparency
   movement. Re-survey the landscape before Phase 2 publishing.
7. **A framework is a second product.** Docs, versioning, compatibility,
   support. The vendored model and the second-app gate are the two levers
   that keep this survivable for a small team.

## Keeping this honest

- This doc follows the guide's badge discipline: everything above is
  **decided, not built** except Phase 0, which is ordinary engineering.
- The quantitative claims here were measured 2026-07-14 and drift; re-measure
  before quoting outward (note: `internal/bot/knowledge.md` §16's "by the
  numbers" undercounts current raw LOC — Go non-test alone now ≈ the quoted
  whole-project figure).
- When the v1 gate is called, Phase 1 starts with a fresh seam survey — this
  document records the 2026-07-14 snapshot, and the code wins where they
  differ.
