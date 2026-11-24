# 🤖 Cloud and Carloku: plans, quotas and usage for moved spaces

Status: **designed, not built** (2026-11-24). Phase 3 of the Carloku
migration (`docs/carlos-deploy.md`); unblocks the seat cap for
"anyone with the link" (`docs/open-join-links.md`).

## The gap

Cloud (`cloud.go`) keeps each space's plan in `cloud.db` and has two
conversations with it, both through controld on the router box:

- **Plan out.** When a space's plan changes (Stripe webhook), and again on
  the 6-hour meter sweep, cloud asks controld to write `LCHAT_ENTITLEMENT`
  and `LCHAT_BLOB_QUOTA_BYTES` into `/data/<host>.env` and restart the space
  (`pushQuota` → `controlSetQuota` → `setInstanceQuota`). Replication class
  goes the same way (`cloudreplication.go`).
- **Usage in.** The sweep reads each space's members, storage, setup state
  and content flag from controld (`GET /instances/{host}/stats`), which reads
  the space's database on the box. The meter and the reaper decide from it.

Every real space now runs on Carloku. Controld answers HTTP 404 for them
(cloud's journal shows the replication push failing for all 14, every
sweep), and its stats come from the router box's leftover copies, frozen
at each move. So a plan change made today never reaches the space, and the
usage cloud sees is stale. Nothing is harmed yet: the meter and the reaper
both skip a space whose stats they can't read, and the stale copies show
spaces as in use.

## The shape

Cloud stops talking to controld about Carloku spaces. It talks to Carloku
for plans, and the space talks to cloud for usage.

### Plan out: cloud writes the space's settings bundle

Each moved space has its own Carloku settings bundle on app `eleven`, named
after its label (`win`, `400`, `james`, …; `carlos env environments`).
Cloud holds one Carloku service credential, `operate` bound to app
`eleven` (the narrowest role that may write a bundle), and sets plain
variables in that bundle:

| Variable | From `cloud.db` | Read by |
|---|---|---|
| `LCHAT_ENTITLEMENT` | `entitlement` | the space at start (`main.go`) |
| `LCHAT_BLOB_QUOTA_BYTES` | the storage cap (`capFor`) | the space at start |
| `LCHAT_PAID_SEATS` | `seats` (0 or absent on a flat tier) | the space at start; join links cap instant joins at it |

The write is `PUT /api/cli/apps/eleven/eleven/config` with
`{"environment": "<label>", "set": {...}}`. Carloku re-renders the space's
environment and restarts it itself when the values changed; a sleeping
space picks them up when it next wakes. So there is no separate restart
call. Cloud writes only when a value differs from what it last wrote
(new `pushed_*` columns, the way `quota_bytes` records the pushed cap), on
the webhook and on the sweep as a backstop.

Which spaces are on Carloku, and their bundle label, is recorded in
`cloud.db` (`carloku_env`), set by the move verbs and backfilled once for
the 17 moved spaces. A space without it still goes through controld, so
the router fleet keeps working until it's retired. The replication push is
skipped for Carloku spaces: Carloku replicates them itself.

**The move sealed these as secrets.** Each moved bundle carries
`LCHAT_ENTITLEMENT` and `LCHAT_BLOB_QUOTA_BYTES` as sealed secrets, not
plain variables (the move verb seals the whole per-space env). They aren't
secret, and cloud can't seal without the fleet's key, so cloud writes them
as plain variables. Open question, to settle on a test bundle before code:
does Carloku refuse a plain variable whose name already exists as a secret,
or layer one over the other? If it refuses, the first push unsets the
secret and sets the plain value in two writes, with the space briefly
reading the default (`free`) in between; doing it in that order keeps the
gap to one restart.

### Usage in: the space reports to cloud

The space already holds `LCHAT_METER_URL` and `LCHAT_METER_TOKEN` (cloud's
per-space credential, used today to relay AI usage). It adds one report:

- `POST <meter base>/api/space-stats` with `{members, storage_bytes,
  setup_complete, has_content}` (the same four facts controld's stats
  returned), on boot and then daily, Bearer the meter token.
- Cloud records them exactly as it records controld's stats today
  (`setStorageBytes`), with the report time.

For a Carloku space the meter and the reaper read these reports instead of
calling controld. A space that hasn't reported recently is skipped, never
reaped: the same rule as a stats error today.

## Credentials

- Carloku: `carlos services create --role operate --app eleven cloud-plan-push`,
  secret into Bitwarden, then into cloud's env as `LCHAT_CARLOKU_TOKEN` (with
  `LCHAT_CARLOKU_CONSOLE=https://console.carloku.com`, account `eleven`).
  Paul's terminal (the secret prints once).
- Meter: nothing new; the space's existing meter token.

## Slices

1. Space: the daily stats report, and read `LCHAT_PAID_SEATS` (exposed to
   the admin side for join links). Server only, ships with the next publish.
2. Cloud: record reported stats; `carloku_env` column + backfill; meter and
   reaper prefer reported stats for Carloku spaces; skip controld calls for
   them (quota, stats, replication).
3. Cloud: the Carloku client and the plan push (webhook + sweep), after the
   secret-vs-plain question is settled on `test-drill2`'s bundle. Credential
   minted by Paul.
4. Join links: "anyone with the link" reads `LCHAT_PAID_SEATS`
   (`docs/open-join-links.md`).

Cloud still runs on the router box for all of this; moving cloud itself
onto Carloku is separate (its database seeds with #1139's `--seed-file`).
