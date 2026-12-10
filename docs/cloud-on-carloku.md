# 🤖 Cloud and Carloku: plans, quotas and usage for moved spaces

Status: plan out and usage in **built** (#1675, #1676; the plan push stays
off until its credential is minted). Create and delete on Carloku
**built** (2026-11-28, § Create and delete), off until `configure
--provision` runs. Phase 3 of the
Carloku migration (`docs/carlos-deploy.md`); unblocks the seat cap for
"anyone with the link" (`docs/open-join-links.md`).

## The gap

Cloud (`internal/cloud/cloud.go`) keeps each space's plan in `cloud.db` and has two
conversations with it, both through controld on the router box:

- **Plan out.** When a space's plan changes (Stripe webhook), and again on
  the 6-hour meter sweep, cloud asks controld to write `LCHAT_ENTITLEMENT`
  and `LCHAT_BLOB_QUOTA_BYTES` into `/data/<host>.env` and restart the space
  (`pushQuota` → `controlSetQuota` → `setInstanceQuota`). Replication class
  goes the same way (`internal/cloud/replication.go`).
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
| `LCHAT_ENTITLEMENT` | `entitlement` | the space at start (`internal/messenger/server.go`) |
| `LCHAT_BLOB_QUOTA_BYTES` | the storage cap (`capFor`) | the space at start |
| `LCHAT_PAID_SEATS` | `seats` (0 or absent on a flat tier) | the space at start; join links cap instant joins at it |

The write is `PUT /api/cli/apps/eleven/eleven/config` with
`{"environment": "<label>", "set": {...}}`. Carloku re-renders the space's
environment and restarts it itself when the values changed; a sleeping
space picks them up when it next wakes. So there is no separate restart
call. Cloud writes only when a value differs from what it last wrote
(new `pushed_*` columns, the way `quota_bytes` records the pushed cap), on
the webhook and on the sweep as a backstop.

Which spaces are on Carloku is read from Carloku itself: a space whose
label has a settings bundle on app `eleven` (the default bundle's GET lists
them). The move verbs create that bundle, so there is no list to keep or
backfill. A space without one still goes through controld, so the router
fleet keeps working until it's retired. The replication push is skipped for
Carloku spaces: Carloku replicates them itself.

**The move sealed these as secrets.** Each moved bundle carries
`LCHAT_ENTITLEMENT` and `LCHAT_BLOB_QUOTA_BYTES` as sealed secrets, not
plain variables (the move verb seals the whole per-space env). They aren't
secret, and cloud can't seal without the fleet's key, so cloud writes them
as plain variables. Checked on a throwaway bundle (2026-11-24): a bundle
holds one value per name, so a plain `set` of a name that exists as a
sealed secret replaces it in the same write (the secret disappears from
`secrets list`, the plain value appears in `env list`). No unset step, no
window where the space reads a default.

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

## Create and delete

New spaces are created on Carloku directly, not on the router box and moved
later. Cloud stays on the router box while this lands; moving cloud itself
is a later step.

### Why service credentials, not platform accounts

Cloud holds two Carloku service credentials on account `eleven` (sqid
`bdr`), both bound to app `eleven`:

- `cloud-provision`, role `instance`: create, read and delete instances.
  Env `LCHAT_CARLOKU_PROVISION_TOKEN`.
- `cloud-plan-push`, role `operate`: write settings bundles. Env
  `LCHAT_CARLOKU_TOKEN` (the plan push above).

Two are needed because the instance doors admit only `instance` and the
bundle write admits only `operate`. `admin` would cover both but also grants
store handovers, so two narrow credentials are better.

Platform accounts (one Carloku account per space) were rejected: a
per-customer credential can't create instances at all, every space would
need its own app and its own release ship, the uploads key would be copied
into every account, and Carloku would bill members, where Eleven's billing
is its own Stripe in `cloud.db`.

Neither path weakens end-to-end encryption. Carloku's console only ever
sees sealed envelopes. Cloud holds a new space's admin token and setup link
for a moment, exactly as it did through controld; both authorise roster
setup, never decryption. No thread, instance or user key is ever made or
seen by cloud.

### Create

`createSpaceHandler` allocates the id as before (`AUTOINCREMENT`, never
reused). The label is `sqids(id)`, the host `<label>.11ch.at`, and the
bundle is named after the label. Then:

1. **Read the sealing key.** One `GET /config` on the default bundle gives
   `secrets_pubkey` and `secrets_account`. App `eleven` is on a fleet, so
   its envelopes are always v2 (bound to account and app) and must carry
   `sealed_to`, the key's fingerprint. The sealing is ECDH P-256 then
   HKDF-SHA256 then AES-256-GCM, in `internal/cloud/seal.go`, pinned to the
   platform's own golden vectors.
2. **Mint in memory:** the admin token, a VAPID pair (as
   `LCHAT_VAPID_KEYS=<pub>:<priv>`: a `.vapid` file beside the DB isn't one
   of the files a Carloku box keeps, so it would be lost on a move), the
   meter token (cloud records only its hash), and a push relay token (below).
3. **Write the bundle** in one `PUT /config` with `if_version: "none"`, so it
   fails closed if the name already exists (a sqid that equals a custom
   label like `team`). On that refusal cloud burns the id and retries once
   with a fresh one. Plain: `LCHAT_ENTITLEMENT`, `LCHAT_BLOB_QUOTA_BYTES`,
   `LCHAT_PAID_SEATS`, `LCHAT_METER_URL`, `LCHAT_GROUP_NAME` (plaintext
   branding; a name Carloku can't carry, one with a quote or backslash, is
   set through the space's admin API once it serves instead). Sealed:
   `LCHAT_ADMIN_TOKEN`, `LCHAT_VAPID_KEYS`, `LCHAT_METER_TOKEN`,
   `LCHAT_PUSH_RELAY_TOKEN`.
4. **Create the instance:** `POST /instances {host, channel: "edge",
   environment: <label>}`, the same call the move verb makes. A platform
   503 or plan cap answers home `at_capacity`.
5. **Readiness:** poll `https://<host>/api/version` over public DNS until it
   answers 200 with an `x-carlos-version` header (the first request is also
   the space's first wake), within 90 seconds. Then mint the setup invite
   through the same public path (`setupinvite.Mint`). As before, a failed
   mint degrades to an empty `setup_link`. The create-to-ready time is
   logged (`cloud: carloku create <host> ready in …`).
6. Finalize the ledger row and answer home `{host, url, setup_link}`,
   unchanged.

If any step after the bundle write fails, cloud deletes the instance if one
was made, unsets every key in the bundle, revokes the push token, deletes
the ledger row, and the id stays spent.

Values that are the same for every space live in the app's default bundle,
which every named bundle inherits: the uploads store (already there),
`LCHAT_FETCH_URL` and `LCHAT_PUSH_RELAY_URL` (`ops carloku fleet app-env`).

**Push relay: one token per space.** Cloud holds the relay's admin token
(`LCHAT_PUSH_RELAY_ADMIN_TOKEN`) and mints a token labelled with the host
for each new space, sealed into its bundle, revoked when the space is
deleted. Self-serve spaces made through controld never had one (controld
never sent it), so native push was off for them; `ops cloud carloku
push-backfill` mints and seals one for each moved self-serve space whose
bundle lacks it (`win`, `400`, …).

**Capacity:** controld's instance cap goes with it. `LCHAT_CLOUD_MAX_SPACES`
caps the ledger (every row, pending included) instead.

**Pause:** stopping controld no longer stops creation on this path, so
`LCHAT_CLOUD_CREATION_PAUSED=1` refuses every create with the usual "try
again later" answer. The drill below bypasses it, nothing else does.

**Demos stay off** on Carloku (Paul, 2026-11-28). Every Carloku instance
replicates and a deleted one keeps its data, so a demo's "no backups,
discarded on expiry" promise can't hold. Cloud refuses a demo create on this
path with a log line naming why, the same `demo_unavailable` answer as a
cloud with demos off, until platform #1465 (instances that aren't
replicated) lands. Nothing in member UI changes.

### Delete and the reaper

A space whose label has a bundle is deleted on Carloku: `DELETE
/instances/{host}` (idempotent: already gone is fine), then every key in its
bundle is unset (Carloku has no verb to delete a bundle yet), then its push
token is revoked. The member delete, the reaper and self-reclaim all use it.
Anything else still goes through controld.

The archive is the platform's parked copy in the fleet bucket
(`prod/<host>/`) plus the uploads under `blobs/<host>/`; both are kept on
delete, and the kept copy also keeps the hostname taken. Recovery is a
`--seed-file` create from a litestream restore. `LCHAT_TRASH_KEEP_DAYS` has
no counterpart.

**Sleeping spaces:** a never-claimed space reports once, sleeps, and its
report goes stale after 36 hours. When the reaper meets a stale report for a
Carloku space it wakes it with one public GET and decides on a later sweep;
the space reports a minute after it wakes. The three guards (never set up,
nobody joined, no content) and the cap of five per sweep are unchanged.

A space that opted into AI also loses its bot sidecar on delete
(§ AI opt-in).

### 🤖 AI opt-in: the space's bot sidecar

When an admin turns AI on, the space asks cloud for its bot sidecar over
its meter token (`POST /api/ai-optin`, #858). On the router box cloud asked
controld, which minted the bot's invite with the space's admin token. A
space on Carloku has no controld, so the work splits differently:

1. **The space mints its own Eleven invite** (`internal/messenger/usage.go`
   `signalAIOptIn`): an agent member labelled Eleven with Eleven's catalog
   entry and a fresh-identity invite (nothing wrapped in it; the bot makes
   its own keypair when it claims). It sends the invite's secret in the
   opt-in body (`{"eleven_invite": …}`). It mints nothing once an Eleven has
   joined, and removes a never-claimed Eleven from an earlier attempt first.
   Unless cloud answers `invite_used: true`, the space removes the bot member
   it just made, so the roster never keeps a ghost Eleven (that is also what
   happens on the router-box path, where controld mints its own).
2. **Cloud seals it into the bots app's default bundle** as
   `LCHAT_ELEVEN_INVITE_<LABEL>`: the name a sidecar of that app reads for
   its own space (`internal/bot/sidecar_carlos.go`). That bundle is read by bot sidecars
   only, and holds the `ANTHROPIC_API_KEY`, which cloud never reads, writes
   or holds. Every write to it restarts the app's sidecars (the same as
   `ops carloku bots`).
3. **Cloud creates the sidecar** on the bots app, named for the space's
   label: the record `carlos sidecars create` writes, with channel and
   placement from the app's sidecar manifest. If it already exists, the
   fresh invite is still sealed, so a sidecar that never claimed picks it up
   on the restart.
4. **The invite leaves the bundle** at the next meter sweep at least an hour
   later (one conditional write for all of them): by then it is spent, or
   something failed and the next opt-in sends a new one.

Cloud refuses (and the space drops its invite) when the space isn't
`<label>.<LCHAT_SPACE_DOMAIN>` of the bots bundle (a sidecar derives its
space from its name, so it would dial the wrong host), or the account's
plan has no room for another always-on sidecar (`at_capacity`). With the
credentials unset, the opt-in still answers "not yet" (HTTP 501, logged);
there is no silent fake.

The sidecar runs only the identities it has a session or an invite for, so
an opt-in sidecar runs Eleven alone (as controld's did). The spaces moved by
hand got Claude and Eleven; since the Claude bot's retirement their sidecars run
Eleven alone too, and the Claude member stays on the roster, inert
(`docs/bots.md` § Retired identities).

**Credentials:** two more Carloku service credentials on the same account,
bound to the bots app (`eleven-bots`), for the same reason create has two:
the sidecar doors admit only `instance`, the bundle write only `operate`.

- `cloud-bots-config`, role `operate`, app `eleven-bots`. Env
  `LCHAT_CARLOKU_BOTS_TOKEN`.
- `cloud-bots-provision`, role `instance`, app `eleven-bots`. Env
  `LCHAT_CARLOKU_BOTS_PROVISION_TOKEN`.

Both or neither: with one, cloud logs `carloku bots OFF` and keeps them off. `LCHAT_CARLOKU_BOTS_APP`
overrides the app name. Cloud logs `cloud: carloku bots on (app …)` at start.

**Platform limits:** Carloku keeps sidecars on one-box fleets for now: a
sidecar create on a fleet with two or more active boxes is refused (409).
When a second box joins fleet `eleven`, opt-ins fail until the platform
lifts that, while existing sidecars keep running. A deleted sidecar's name
stays taken while its data is kept, which is fine: labels are never reused.

E2EE is unchanged. The invite is a claim secret that unlocks no key, the
bot's private key lives only in its sidecar, and bot code runs only there,
never in the space's server or in cloud.

### Timers and jobs

Cloud's sweeps run in-process (`reapLoop`, `demoReapLoop`, `meterLoop`). On
Carloku a hibernating instance stops them, so cloud also serves `POST
/jobs/reap`, `/jobs/meter` and `/jobs/demo`, for `carlos schedule`, checked
against `CARLOS_ADMIN_TOKEN`. The loops stay for the router box and
self-hosters.

🤖 **Cloud itself on Carloku** (built, not yet moved): `ops carloku service
plan|app|env|cutover|rollback|retire cloud` moves it to the app
`eleven-cloud` (fleet `eleven`, `LCHAT_SERVICE=cloud`,
`cloud.elevenmessenger.com`). Freeze-style: `lchat-cloud` stops on
elevenbox, `lchat service snapshot cloud` seeds the one instance (ids carry
on), the instance is born with `LCHAT_CLOUD_CREATION_PAUSED=1`, and the
cutover declares `carlos schedule` entries `reap` and `meter` (every 6h) and
`demo` (every hour) before DNS moves. The bundle comes from the `cloud.env`
note, JSON values as `NAME_B64`, minus the control settings and
`LCHAT_CLOUD_ID_LEDGER`. Cloud must be the app's only instance (a schedule
fires on every instance). Afterwards: `ops cloud carloku drill`, then
`ops creation resume --apply`, which flips the bundle line. Rollback
disarms the Carloku copy (schedules, pause, its Carloku credentials) before
restarting elevenbox's unit.

### DNS

`*.11ch.at` points at kepler, the one serving fleet box (Paul, 2026-11-28),
so cloud needs no DNS credential. Before the flip, every `11ch.at` name
still served by elevenbox gets its own A record (`tunnel.11ch.at` and any
canary or space still routed there): `ops carloku fleet point-wildcard`.
When a second fleet box joins, the wildcard can't point at both: that needs
per-instance DNS or fleet ingress from the platform.

### Run order (Paul's terminal)

1. `ops cloud carloku configure` (the plan push) and `configure --provision`
   (the provision credential, the relay admin token, creation left paused).
2. `ops carloku fleet app-env --urls --apply` (fetch and push relay URLs).
3. `ops carloku fleet point-wildcard --to <kepler> --apply`.
4. `ops cloud carloku drill`: one real create and one reap of it, timed.
5. `ops cloud carloku push-backfill` (lists bundles lacking a token), then
   `ops cloud carloku push-backfill <labels…> --apply`.
6. `ops creation resume --apply`.

Rollback at any point: remove `LCHAT_CARLOKU_PROVISION_TOKEN` from
`cloud.env` (`configure --provision --off`) and creation goes back through
controld.

🤖 **Bots on AI opt-in** (§ AI opt-in), once its server change has merged:

1. `ops carloku deploy eleven-bots`: the bots app's build must run
   Eleven-only sidecars (an older one crash-loops on the missing Claude
   session). The next step checks it and refuses otherwise.
2. `ops cloud carloku configure --bots` (dry run: checks the bots app, says
   what it would mint), then `--bots --apply` in your own terminal. It mints
   `cloud-bots-config` and `cloud-bots-provision`, merges both into the
   `cloud.env` note, seals them into cloud's bundle (or the box's env while
   cloud is there), and waits for `carloku bots on`.

Rollback: `ops cloud carloku configure --bots --off --apply` (the opt-in
answers "not yet" again; sidecars already made keep running).

## Credentials

- Carloku: `carlos services create --role operate --app eleven cloud-plan-push`,
  secret into Bitwarden, then into cloud's env as `LCHAT_CARLOKU_TOKEN` (with
  `LCHAT_CARLOKU_CONSOLE=https://console.carloku.com`, account `eleven`).
  Paul's terminal (the secret prints once).
- Carloku: `carlos services create --role instance --app eleven
  cloud-provision`, the same way, as `LCHAT_CARLOKU_PROVISION_TOKEN`.
- Push relay: its admin token (Bitwarden `push.env`) as
  `LCHAT_PUSH_RELAY_ADMIN_TOKEN` in cloud's env.
- 🤖 Carloku: `cloud-bots-config` (`operate`) and `cloud-bots-provision`
  (`instance`), both `--app eleven-bots`, as `LCHAT_CARLOKU_BOTS_TOKEN` and
  `LCHAT_CARLOKU_BOTS_PROVISION_TOKEN` (§ AI opt-in): `ops cloud carloku
  configure --bots --apply`, your own terminal.
- Meter: nothing new; the space's existing meter token.

## Slices

1. Space: the daily stats report, and read `LCHAT_PAID_SEATS` (exposed to
   the admin side for join links). Server only, ships with the next publish.
2. Cloud: record reported stats; the meter and the reaper prefer a fresh
   report over controld (#1675, with slice 1).
3. Cloud: the Carloku client and the plan push (webhook + sweep), finding
   moved spaces by their bundle and skipping their replication push (#1676).
   Switched on by a credential Paul mints.
4. Join links: "anyone with the link" reads `LCHAT_PAID_SEATS`
   (`docs/open-join-links.md`).

Create and delete (§ Create and delete):

5. Cloud: the Carloku client grows sealing, bundle create and clear, and
   the instance doors. Dormant.
6. Cloud: controld optional, `LCHAT_CLOUD_MAX_SPACES`, base64 forms of the
   JSON env values, the `/jobs/*` endpoints.
7. Cloud: create on Carloku (with the push token, pause and drill).
8. Cloud: delete on Carloku, the stale-report wake, AI opt-in "not yet".
9. Ops: `configure --provision`, `app-env`, `point-wildcard`, `drill`,
   `push-backfill`.

Then: moving cloud itself onto Carloku (§ Timers and jobs; its database
seeds with #1139's `--seed-file`, while the fleet has one box). Later:
retiring controld.

🤖 10. Bots on AI opt-in (§ AI opt-in): the space mints its Eleven invite,
cloud seals it into the bots app and creates the sidecar. Off until the two
bots credentials are set.
