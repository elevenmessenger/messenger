# 🤖 The dev mesh — a cut-off, relaxed, two-node staging fleet

Status: **plan agreed 2026-07-16** (Paul). The Helsinki node exists; the Dublin
node is provisioned by `infra/dev-mesh/`. This document is the plan of record for
the dev environment *and* the per-country production model it exists to rehearse.

## Why this exists

The production fleet is deliberately hard to touch: WireGuard-only SSH, root
login disabled, a file-copy-free operator allowlist, a public SSH ledger. That
posture is correct for prod and it makes iteration slow — a single control-binary
swap needs a rescue-console boot. We keep hitting that wall while the
infrastructure itself is still being built (managed-AI provisioning, the
per-country mesh, off-box sidecars).

The dev mesh is the answer: a **separate, relaxed, disposable** fleet where we can
stand things up and tear them down without the security dance — while still being
**mesh-aware**, so nothing we build assumes a single box and everything rolls out
to prod the compliant way (signed release channel + self-update, never manual root
surgery).

## Topology

Two nodes, two providers, two countries — the smallest fleet that proves the
distribution model rather than merely asserting it:

| node | provider | location | country label | arch | specs |
|------|----------|----------|---------------|------|-------|
| `fi` | Hetzner Cloud | Helsinki | `fi` | amd64 | 2 vCPU / ~4 GB (`157.180.123.183`) |
| `ie` | AWS EC2 | eu-west-1 (Dublin) | `ie` | arm64 (Graviton) | `t4g.small`, 2 vCPU / 2 GB |

Cross-arch on purpose: the release feed builds amd64 + arm64 every publish, so a
mixed-arch mesh proves both binaries deploy and interoperate for free. Both nodes
run Ubuntu 26.04 to mirror prod (and catch OS-specific behaviour like sudo-rs
early).

## Naming — env-outermost, mirroring prod

Prod's per-country scheme is `<space>.<cc>.11ch.at` (e.g. `xyz.ie.11ch.at`),
rooted at bare `11ch.at`. Dev is a **parallel universe** rooted at `dev.11ch.at`,
with the identical country structure beneath it:

```
prod:  xyz.ie.11ch.at        rooted at  11ch.at
dev:   xyz.ie.dev.11ch.at    rooted at  dev.11ch.at
```

So `ie.dev.11ch.at : dev :: ie.11ch.at : prod`. Every dev name sits under one
structural root (`dev.11ch.at`), which is what makes "cut off from prod" a
property of the name tree, not just of config. Wildcards, one per country-env:

- `*.fi.dev.11ch.at` → the Helsinki node
- `*.ie.dev.11ch.at` → the Dublin node

(Env-outermost beats env-in-the-middle — `*.dev.ie.11ch.at` would make dev a child
of the *prod* Irish zone, fragmenting "everything dev" and reading as if dev were
part of prod-IE rather than sealed off from it.)

## Cut-off guarantees — structural, not conventional

The dev mesh must be **incapable** of touching prod, by construction:

- **Separate object store.** A dedicated `eleven-dev-mesh-<acct>` S3 bucket holds
  the dev mesh's membership heartbeats, hibernation lease + replicas, and instance
  DBs. Mesh membership is just S3 heartbeats under a prefix — a *different bucket*
  means a dev node physically cannot join the prod mesh, even misconfigured.
- **Separate release channel.** Dev boxes point `LCHAT_UPDATE_MANIFEST_URL` at a
  dev feed (or a `dev-*` channel), so a dev publish can never reach a prod box and
  a prod publish never surprises dev. Promotion to prod is a deliberate, separate
  publish.
- **Test secrets only.** A dev/sandbox `ANTHROPIC_API_KEY`, Stripe *test* keys,
  a dev VAPID pair — never a prod credential. Dev holds no member data, so the
  "country in a hostname is a public promise" rule that governs prod does **not**
  apply here: `fi`/`ie` in dev are mechanism-exercise, no residency obligation.
- **Relaxed access.** Key-based SSH (root on Hetzner, `ubuntu` + sudo on AWS),
  ingress scoped to the operator IP. No WireGuard, no no-root, no ledger — the
  whole point is friction-free iteration. "Relaxed" still means *authenticated*
  (key-gated, IP-scoped), not open.

## Access split — instance role vs scoped key

The two providers reach the shared dev S3 differently, mirroring how prod's
mixed fleet will:

- **Dublin (AWS)** uses an **EC2 instance role** — no AWS keys ever land on the
  box (the clean path every AWS node follows).
- **Helsinki (Hetzner)** can't assume a role, so it gets a **scoped IAM user**
  (`eleven-dev-mesh-fi`) whose policy is confined to the dev-mesh bucket — the
  shape a non-AWS provider's credential takes in the co-op model. The access key
  is sealed into the vault, never committed.

## Mesh wiring

Each node runs the full plane (router + control; the Dublin node also runs cloud
as the dev provisioner) and joins the mesh via:

- `LCHAT_MESH_SELF=https://<cc>.dev.11ch.at` (its peer-reachable base) — absent
  means no mesh, so this is the switch that opts a node in.
- `LCHAT_HIBERNATE_BUCKET=eleven-dev-mesh-<acct>` — the shared store; membership,
  lease, and replicas all live here.
- The wildcard cert per node is per-host autocert (HTTP-01) for the instances it
  serves — the dev bucket is not a trust domain the wildcard key may cross, same
  rule as prod (invariant 7).

## The production model we're rehearsing — per-country meshes

Dev exists to build the prod endgame safely. That endgame (design, not yet built):

- Every country is its own subdomain (`ie.11ch.at`, `nl.11ch.at`, …) with a
  wildcard pointing at that country's mesh. Routing splits into **coarse+stable**
  (which country, in DNS — a country wildcard almost never changes) and
  **fine+dynamic** (which box owns a space, via the in-country S3 lease + HRW +
  proxy). A London space stays in London; no cross-country proxy hop.
- Data residency becomes a property of the name: a country's ciphertext lives in
  that country's object store. This is a **public promise** the infra must be able
  to keep before a country subdomain ships.
- The per-country substrate is what the provider co-op (#575) eventually plugs
  into: `*.ie.11ch.at` can point at any enrolled in-country provider's mesh.

**Three decisions to settle before writing prod per-country provisioning** (open):

1. **Country-in-name = "lives there" or "born there"?** If the hostname encodes
   the serving country, a cross-country move is a hostname change → per-origin
   re-key (breaks the "a space's name survives every migration" invariant). Near
   term "lives there" is simple; revisit if cross-country relocation becomes real.
2. **One global id ledger, or per-country?** Global keeps `sqids(id)` unique
   fleet-wide; per-country (so `xyz.ie` and `xyz.uk` can coexist) matches the
   residency story and "any provider in the country" but makes creation
   country-aware. Lean: per-country.
3. **Per-country object store is a *primary*, not a mirror.** The single-writer
   lease needs a consistent store; an eventually-consistent mirror breaks its CAS.
   Each country's store is authoritative for its own spaces (possibly a national
   provider's S3-compatible store — which also proves storage-portability).

## Sidecar placement — the mesh-aware provisioning problem

The managed-AI sidecar holds a bot key and sees plaintext, so it must run **in the
same country as its space** — the same residency boundary. Today's `attachBot`
stages the sidecar env on the *cloud* box, not on whichever box HRW-owns the
space; on a multi-box mesh that mis-provisions. The general rule the dev mesh must
prove: **provisioning resolves opt-in → the space's placement → the sidecar host
for that mesh**, and the sidecar is staged there (co-spawned on the owning box
now; a dedicated in-country bot-host later, the phase-4 VPC tier of
`docs/ai-provisioning.md`). This is why the provisioning had to be designed now
rather than retrofitted: the single-box shortcut doesn't generalise.

## Bootstrap sequence (per node)

1. `scp` the release binary for the node's arch to `/opt/lchat/incoming/`.
2. `sudo /opt/lchat/lchat bootstrap` — installs the systemd units + version store.
3. Write `/data/router.env` (mesh self, hibernate bucket, wildcard domains, AWS
   creds for the Hetzner node) and the service envs (control, cloud on Dublin).
4. `lchat add-instance <sqid>.<cc>.dev.11ch.at` to mint the first space, or let
   the dev cloud provisioner create them.
5. Point `LCHAT_UPDATE_MANIFEST_URL` at the dev feed and enable
   `lchat-update.timer` — from here the node self-updates like prod, including its
   control binary (#981).

## Current state (2026-07-16) — mesh ENABLED, per-country placement proven live

Both boxes run `lchat-router` + a test instance under per-host autocert
(HTTP-01), with `lchat-update.timer` **disabled** (a dev box must not pull the
prod feed — there's no dev feed yet). They now form a **cross-box mesh** on the
shared `eleven-dev-mesh-<acct>` bucket (`/data/router.env` on each carries
`LCHAT_HIBERNATE_BUCKET` + `LCHAT_MESH_SELF` + `LCHAT_MESH_DOMAINS` +
a shared `LCHAT_MESH_TOKEN`; Dublin's S3 creds come from its instance role,
Helsinki's from the vault-sealed `dev-mesh-fi.env`):

- `one.ie.dev.11ch.at` — AWS Dublin, arm64. Router `placement scoped to [ie.dev.11ch.at]`.
- `one.fi.dev.11ch.at` — Hetzner Helsinki, amd64. Router `placement scoped to [fi.dev.11ch.at]`.

**Per-country HRW placement — built and proven end-to-end** (the finding that
shaped this fleet, now closed). The problem, fixed in the messenger PR
(`mesh.go`/`heartbeat.go`/`meshreplicate.go`, branch `mesh-domains`):

1. **HRW wasn't domain-scoped.** `owns`/`remoteOwner` ranked owners over *all*
   live boxes, not just boxes whose `LCHAT_MESH_DOMAINS` cover the host — so with
   per-country domains HRW could name the `fi` box owner of an `ie.dev` host, which
   the `fi` box then refuses as out-of-scope: a deadlock. **Fix:** each box
   advertises its domains via a sibling S3 object (`mesh/members-domains/`), and
   both ownership and route replication scope to boxes whose domains cover the
   host (`candidatesFor`). This also makes each box the reliable HTTP-01 authority
   for its own country (point 2 below).
2. **HTTP-01 can't cert cross-box** with per-country wildcards each pointing at one
   box; the DNS-01 wildcard escape hatch is refused on principle (that token
   controls the whole prod `11ch.at` zone and must never live on a relaxed dev
   box). Domain-scoped placement means the owner box is always the box DNS points
   at, so per-host HTTP-01 just works.

Proof on the live two-box mesh (both directions): a hibernating **adversarial**
host — one raw HRW would assign to the *other* box — was owned, woken, and served
`200` by its *own* country's box, never proxied across, and its route was never
replicated to the other box. `t0.ie.dev.11ch.at` woke on Dublin; `t0.fi.dev.11ch.at`
on Helsinki (both build `90a6dee0`). Hibernation restore also needs the bucket
policy to allow `s3:GetBucketLocation` (embedded Litestream resolves the region on
wake) — added to `infra/dev-mesh/storage.tf`'s `mesh_rw` policy.

Still open on this fleet: a dev release feed/channel (so dev self-updates cut off
from prod), then managed-AI on dev.

## Rollout discipline — the load-bearing rule

**Everything ships via the release feed + self-update; nothing ships via manual
root box surgery.** A change is proven on the dev mesh (publish to the dev feed,
watch both nodes converge, exercise it across the two-box topology) *before* it is
published to the prod feed. The dev mesh is where we find single-box assumptions
and rollout breakage — the whole reason it is a mesh and not a single box.
