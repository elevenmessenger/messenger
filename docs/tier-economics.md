# 🤖 Tier economics — what a space costs us, what a space pays us

This is the public record of how Eleven's space-upgrade prices relate to what
spaces actually cost to run. It exists because of a commitment made in #562:
**the price is the cost plus resilience, and that should be a checkable
claim.** When the public ledger ships (#550 Part 11), this document is the
cost-model half of the books; until then it's the working version, re-derived
whenever prices or input rates change.

Living doc: the *formulas* are the contract; the *numbers* are a snapshot
(dated below). If you're reading this to make a decision, re-derive first.

## Principles (decided in #562, held here)

- **Self-hosting is free forever.** The paid thing is our hosting convenience,
  never the software.
- **We can only price what ciphertext exposes**: storage bytes, member counts,
  space counts. Never content, never analytics.
- **Paying deanonymizes you to Stripe, not to us.** The ledger holds two opaque
  Stripe ids, a tier key, and a period end per paid space — no email, name, or
  card detail, ever.
- **The free tier is first-class.** Constraints (storage quotas) ratchet later
  and only for *new* spaces; existing spaces keep what they have.
- **AI is never bundled.** Model tokens are the one marginal cost that can
  dwarf a subscription; bot/AI usage is a metered add-on (design in #562).

## The price book (as of 2026-07-11)

| Tier | Price | Billing |
|---|---|---|
| Family | €5/year | annual only |
| Community & Friends | €4/month or €40/year | toggle |
| Business | €99/month or €999/year | toggle |

What paying buys today: the space stops counting toward the account's
three-space creation limit, it is never reclaimed as unused, and it carries a
larger storage allowance (below).

## Storage allowances (as of 2026-07-11 — insurance-grade)

Space creation is also gated by an account quota (3 free spaces; paid spaces
don't count) and, when the home server enables it, a hashcash proof-of-work
per creation — the anti-Sybil cost that runs inside the create animation.

| Tier | Included storage |
|---|---|
| Free | 1 GB |
| Family | 5 GB |
| Community & Friends | 10 GB |
| Business | 25 GB |

These are deliberately **conservative, box-sized caps** — the shared machine
currently holds ~38 GB of disk, so today's allowances are insurance against
any one space exhausting it, not the product's ambition. The steady-state
allowances this document's break-evens support (~20 GB Family, ~100–200 GB
C&F, ~1–2 TB Business) arrive when attachment storage moves off-box to R2
(#550); raising a cap is one config change. Uploads past an allowance are
refused (nothing is ever deleted, and messages always keep working).

## Input rates (snapshot, 2026-07-11)

| Input | Rate | Source |
|---|---|---|
| Stripe fee (EU consumer card) | 1.5% + €0.25 per charge | Stripe pricing; EUR settlement, no FX |
| Attachment storage (R2) | ~€0.014/GB-month | $0.015, zero egress |
| DB snapshots (S3) | ~€0.021/GB-month | $0.023 |
| Box (whole cloud plane) | ~€35/month | Hetzner + fixed services |
| Resident-process slot | ~€0.81/month | box ÷ 40-instance capacity |

**Hibernation is live in production** (the activator, #550 Part 4: running on
the box against the real S3 bucket, verified by a hibernating canary
instance), and spaces adopt it **per-host** as the rollout proceeds
(`routes.hibernate`). A flagged space that goes idle is an S3 prefix, not a
process — marginal cost while asleep is storage alone, and the slot rate
applies only to the fraction of time it's awake. The estimates below model a
flagged space; a not-yet-flagged space still carries the full resident slot
rate (~€9.70/year at full box density), which trims its margin by that amount
until its flip. One deliberate permanent exception: **a space with a bot
sidecar never sleeps** (the sidecar's WebSocket holds it awake) — one more
reason AI usage carries its own meter instead of hiding in a flat price.

## Durability per tier — the replication ladder (decided 2026-07-14)

The fleet's S3 bill is ~100% Tier-1 *requests*, not data (#836), and the one
request stream that scales with activity is litestream's change-driven WAL
sync — worth pennies a year on a quiet space and up to ~€145/year on a
worst-case space that writes every second around the clock. That cost profile
is why durability is now a **per-plan replication class** on the activator's
replica (`routes.replication`; mechanism #866, billing push #869):

| Tier | Class | Awake sync cadence | Hard-crash loss window | Request cost/yr (est.) |
|---|---|---|---|---|
| Business | `stream` | change-driven ~1s | seconds | ~€2–20 typical; ~€145 worst case |
| Community & Friends | `batched` | at most every 5m | minutes | ≤ ~€0.50 |
| Free + Family | `daily` | at wake + every 24h | up to a day | pennies |

Three things the ladder deliberately does **not** change:

- **Every graceful path flushes in full** — idle sleep, deploy, restart,
  shutdown all checkpoint the space to S3 regardless of class. The class only
  bounds what a *sudden* box loss can take, and only while awake.
- **Hibernation's parked copy is always exactly current** — sleeping on a
  lower rung is not a weaker backup; the rung applies to awake windows only.
- **Nothing about confidentiality** — the replica is the same ciphertext the
  server already holds.

The honest member-facing framing (held in the changelog and any plan copy):
*backed up every time your space goes quiet, and at least nightly; a
catastrophic server failure may cost the most recent hours on Free/Family,
minutes on Community, seconds on Business.* One caveat priced in above: a
space with a bot sidecar never sleeps, so for those the "at least nightly"
floor is the real day-to-day cadence on the daily rung.

**One Business plan, not a "Business Plus" (decided 2026-07-14).** The full
resilience stack — streaming replication, the retention ladder behind
point-in-time restore, room to tighten the crash-failover window — costs
€2–20/year on realistic Business spaces against €999–1,188/year of revenue.
A resilience delta that small can't carry a second paid tier: splitting it
would add a Stripe price pair, picker copy, and a matrix cell to explain,
to sell something we can afford to include. So Business simply *includes*
best-available durability, and the ladder stays three legible rungs priced
by what they actually cost. If a segment ever demands contractual RPO/RTO,
multi-region replicas, or compliance-grade restore drills, that's a
custom/Enterprise conversation — negotiated, not a checkbox tier — and the
books will show its costs separately when it exists.

## The model

For a tier with gross annual revenue `G` across `n` charges/year:

```
net      = G − (0.25 × n) − (0.015 × G)          # Stripe fees out
cost     = GB_stored × storage_rate × 12          # media, the only real dial
         + slot_rate × 12 × awake_fraction        # compute while awake
         + repl_requests                          # by replication class (see Durability):
                                                  #   daily/batched ≈ €0; stream ≈ €2–20
         + ~€0.10                                 # wakes, other requests, push (noise)
profit   = net − cost
break_even_GB = net ÷ (storage_rate × 12)         # where a space stops covering itself
```

Message *text* is never material: a decade of busy family chat is ~50 MB
(~€0.01/year). The only way a space outspends its price is stored media.

## Estimates per tier (snapshot, 2026-07-11)

Usage profiles are typical-case estimates, not caps:

| Tier | Gross/yr | Net/yr | Profile (est.) | Cost/yr (est.) | Profit/yr (est.) | Margin | Break-even storage |
|---|---|---|---|---|---|---|---|
| Family €5/y | €5.00 | €4.68 | 10 members, 5 GB, mostly asleep | ~€1.00 | ~€3.70 | ~74% | ~28 GB |
| C&F €40/y | €40.00 | €39.15 | 40 members, 25 GB, awake ~20% | ~€6.30 | ~€32.90 | ~82% | ~230 GB |
| C&F €4/m | €48.00 | €44.28 | same | ~€6.30 | ~€38.00 | ~79% | ~265 GB |
| Business €999/y | €999.00 | €983.77 | 150 members, 100 GB, awake ~50% | ~€22.00 | ~€962 | ~96% | ~5.9 TB |
| Business €99/m | €1,188.00 | €1,167.18 | same | ~€22.00 | ~€1,145 | ~96% | ~7 TB |

Readings:

- **Break-even storage is the number that matters.** A Family space must hold
  ~28 GB of media *forever* before €5/year stops covering it. That makes
  #561's storage quotas easy to set generously: ~20 GB Family, ~100–200 GB
  C&F, ~1–2 TB Business keeps every tier structurally unable to lose money
  while feeling unlimited in practice.
- **Stripe's fixed fee punishes small monthly charges.** Family pays 6.5% of
  gross in fees on its single annual charge; a hypothetical €0.42/month
  Family would pay ~11×. C&F monthly hands Stripe €3.72/year vs €0.85 on
  annual. The picker defaults to Annual for this reason (and because a space
  is a years-scale commitment).
- **The fixed floor is small.** The whole plane costs ~€420/year; roughly 85
  Family spaces, or a dozen C&F annuals, or one Business space cover it
  outright. Beyond that, margin is contribution toward resilience and the
  co-operative endgame (#550 Part 10).
- **Business margin is deliberately not an infra story.** At ~96% margin the
  price is buying priority support, SLAs, and features to come — not bytes.
  If that feels wrong when the books go public, that's the conversation the
  books exist to force.

## What could invert these numbers

1. **AI/bot usage** — excluded above by design; metered add-on or BYO key.
2. **Media hoarding past break-even** — bounded by #561 quotas when they land.
3. **A space that never sleeps** — bot-sidecar spaces; today that's a known
   subsidy, priced into the margins above.
4. **Rate changes** — Stripe, R2/S3, or box pricing move; re-derive.

## Re-deriving

Update the two snapshot tables (input rates + estimates) and the date stamps;
the formulas don't change. Current prices live in the provisioner's price book
(`LCHAT_STRIPE_PRICES` on the cloud service; see
`cloud-provisioner.md § Billing`); money truth lives in the Stripe dashboard;
entitlement truth in the provisioner ledger. Related: #550 (architecture +
public books), #561 (limits/meters), #562 (pricing decisions), #614
(member→admin subscriptions — a different product, same Stripe account).
