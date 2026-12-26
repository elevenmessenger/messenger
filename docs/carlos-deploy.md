# 🤖 Deploying Eleven on CARLOS

> How Eleven ships to a [CARLOS](https://github.com/carlosframework/platform)
> deployment, and the exact commands that put the first space live on
> `carlos.exciting.io` (2026-08-14). Everything here is `carlos` CLI —
> **no SSH, no AWS console, no box surgery**, which is the platform's own
> standing rule for day-to-day administration.

## Where this stands — Carloku (2026-10-01)

Eleven is **migrating onto Carloku** (console.carloku.com, account `eleven`,
sqid `bdr`), the hosted CARLOS platform. The plan of record is the platform
repo's `docs/superpowers/specs/2026-08-29-eleven-carloku-migration-design.md`;
in short:

1. **Proving** — the throwaway app `proving` (`proving.bdr.oncarlos.com`) on
   the shared Carloku fleet: release delivery, the product end to end, a bot
   sidecar, and what becomes of the hooks host (`in.<host>` is two labels,
   which an instance record refuses).
2. **The fleet** — our existing boxes are drained one at a time (mesh
   relocate), reinstalled as an `eleven` customer fleet running `carlos
   agent`, and spaces move back host by host with a per-host DNS flip. Old
   and new share the hibernate bucket and prefix, so nothing is copied.
3. **The shared services** (home, push, cloud, connect, fetch, links) follow
   as CARLOS apps on their existing hostnames. 🤖 One app per service
   (`eleven-<svc>`, placed on fleet `eleven`), each instance seeded from its
   elevenbox database and the public name attached on top, through
   `./deploy/ops carloku service plan|app|env|cutover|rollback|retire <svc>`
   (the script header is the procedure; `env` and `cutover` run in the
   operator's own terminal). 🤖 Cloud's provisioning redesign is done (it
   creates on Carloku), so it moves the same way, last, freeze-style, with
   its sweeps as `carlos schedule` entries
   (`docs/planet-scale-guide/spaces.html#cloud-on-carloku`).
4. Eleven's own release machinery (router, updater, bake windows, signed
   feed) is deleted.

Releasing to Carloku is one command — build both architectures, ship, point
`edge` at it, watch every route serve the build:

```sh
./deploy/ops carloku deploy [app]     # default app: proving; main-only except scratch apps
./deploy/ops carloku status [app]
```

**`edge` is production on Carloku.** Eleven's apps have exactly one channel
and never a pipeline — no promote ladder, no bake window (the platform's
default since 2026-08-19, and Eleven's own since #1552).

What changed since the walk-through below: sealed secrets work on Carloku
(`carlos secrets set`); sidecar records are a platform verb (`carlos
sidecars`, platform #223, with an `args` field — `lchat sidecar` is kept as
the default-argv synonym); and a socket-fronted instance that mints its own
admin token now logs the real host and **never the token** (a CARLOS host
ships stdout to the console) — take a space over by seeding
`LCHAT_ADMIN_TOKEN` as a sealed secret.

**Bots on Carloku** run as sidecars of a **separate bots app** (default
`<app>-bots`), never of the space's own app: `./deploy/ops carloku bots <app>
--space <host> [--bots-app <a>] [--place fleet/<f>]` (with the space's admin
token in `LCHAT_ADMIN_TOKEN`). The bots app's config bundle is read only by
bot sidecars, so the `ANTHROPIC_API_KEY` and the one-time invites never reach
a chat server. Each sidecar is named for its space's first label and works
out the rest itself (`internal/bot/sidecar_carlos.go`): its space URL from `LCHAT_SPACE_DOMAIN`,
its session in its own replicated database (`<db>#Eleven`), and its invite from
`LCHAT_ELEVEN_INVITE_<LABEL>` (unset once claimed). 🤖 A `#Claude` session in
that database, from before the Claude bot was retired, is no longer opened
(`docs/bots.md` § Retired identities). This replaced a platform change (sidecars binding their
own config environment, carlosframework/platform discussion #340), which
three review rounds couldn't make safe; the separate app needs no platform
change at all. New spaces later get their bot the same way the platform
creates the space — an app-held credential calling `carlos sidecars create`.

🤖 Carloku stops a sidecar after an hour and starts it again, whatever it's
doing, unless the app says otherwise (`-max-run`; `-no-hibernate` is about being
idle and doesn't change it). We ask for a day (`BOTS_MAX_RUN` in
`deploy/ops-carloku.sh`), so one that has got stuck is still freed.
`./deploy/ops carloku bots-limit` asks for it on a bots app made before this.
**Asking hasn't worked yet.** It was set on 25 December 2026 at 22:41 UTC, and on
26 December the bots were still stopped every hour. We don't know why: the
setting may only reach a sidecar when it's created. Until the logs show
otherwise, expect a bot to be stopped every hour.

**Still open in Phase 1:** where webhooks go. `lchat hooks run` serves
`in.<host>`, two labels under the zone, which CARLOS's one-label host rule
refuses for instance records; a webhook URL is handed to third parties, so
renaming it is a member-visible change, not a detail.

The rest of this document is the original 2026-08-14 walk-through on
`carlos.exciting.io`, kept for its reasoning; its commands are the
`ops carloku` verb's ingredients.

## What CARLOS asks of the binary

A CARLOS **binary app** must:

- accept `-socket <path>` and serve HTTP on that unix socket (the agent
  spawns exec-backed instances as `<bin> --socket <sock> --db <db>`),
- accept `-db <path>` for its database,
- answer `GET /healthz` with 200 within 10s of exec (`carlos vet -boot`
  enforces it; the activator health-gates a woken instance on the same
  socket).

Eleven already had `-socket` and `-db` — they are how the instance router
fronts an instance. `/healthz` was added for CARLOS (`internal/messenger/server.go`,
`getHealthz`): untokened, body `ok`, touches no database, so it reports on
the process and never on the space.

## The shape: an instance app, one process per space

Eleven is a per-space server — its own process, its own SQLite database,
its own admin token. That maps onto CARLOS's **instance app**: an app
manifest opts in, then each space is an *instance record* in the deployment
bucket, which the box agent reconciles into a route
(`Socket /run/carlos/<host>.sock`, `DBPath /data/<host>.db`, hibernating,
following a release channel). Placing a space is a data write, never host
surgery.

Hosts are `<label>.<account-sqid>.<apps-domain>` — on `carlos.exciting.io`
the first space is `eleven.bab.carlos.exciting.io` (`bab` = the built-in
`ops` account). Wildcard DNS for the apps domain already points at the
edge, so a new space needs no DNS step.

## The deployment, end to end

Every command below was run as-is. `carlos` is one static binary
(`make build` in the platform checkout, then onto `$PATH`).

### 1. Log the terminal in

```sh
carlos auth login -console https://carlos.exciting.io -label "james@katherine (eleven deploy)"
# prints a code; approve it at https://carlos.exciting.io/auth/cli in a
# browser already signed in to that console (the code is typed, never linked)
carlos auth whoami
```

The token lands in `~/.carlos/credentials` (0600), expires in 90 days, and
is revocable at `/auth/cli/tokens`. On a box or in CI you would *not* log
in — see the platform README.

### 2. Claim the app name

```sh
carlos apps create -app eleven          # account defaults to ops (bab)
```

### 3. Build the release

Both Linux architectures, each named exactly for its target — the artifact
key a host looks itself up by is `GOOS-GOARCH`, not a build filename:

```sh
VER=$(git rev-parse --short HEAD)
OUT=/tmp/eleven-ship/linux-amd64 ARCH=amd64 ./deploy/build-linux.sh "$VER"
OUT=/tmp/eleven-ship/linux-arm64 ARCH=arm64 ./deploy/build-linux.sh "$VER"
```

Shipping both means the release runs on whatever the box turns out to be;
one ship request may carry up to 8 parts / 256 MiB.

### 4. Ship and promote

```sh
cd /tmp/eleven-ship
carlos ship -account bab -app eleven -version "$VER" linux-amd64 linux-arm64
carlos promote -account bab -app eleven "$VER" canary/eleven
carlos channels -account bab -app eleven
```

Versions are immutable: re-shipping the same bytes under the same version
succeeds, different bytes are refused. The ladder is
`canary/<name>` → `edge` → `beta` → `stable`; **`stable` is deliberately
not promotable from the CLI** (it needs a passkey step-up in the browser),
so the first space follows `canary/eleven` and moves up the ladder
deliberately.

### 5. Turn on instances, then create the first space

```sh
carlos instances enable -app eleven -channel canary/eleven
# -> enabled instances for eleven under bab.carlos.exciting.io

carlos instances create -app eleven -host eleven.bab.carlos.exciting.io
carlos instances list -app eleven
```

`enable` writes the app's instances manifest (its domain suffix and the
channel stamped into every record); `create` writes one create-only
instance record. The box's reconcile pass mints the route on its next tick
— in practice the space answered within seconds:

```sh
curl -s https://eleven.bab.carlos.exciting.io/healthz     # ok
curl -s https://eleven.bab.carlos.exciting.io/api/version # {"build":"09d5e042",...}
```

The `build` field is the git short sha the binary was stamped with, so a
deploy can prove *which* binary is serving rather than that *something* is.

### 6. Per-app config

```sh
carlos env set -app eleven "LCHAT_GROUP_NAME=Eleven on CARLOS"
carlos env list -app eleven
carlos env sync -app eleven      # ask for immediate convergence
```

**The home server, and the bounce it causes.** `index.html` sends a
signed-out visitor to `window.__homeOrigin` before first paint — that is the
hosted product's front door, and a CARLOS space keeps it: `LCHAT_HOME_ORIGIN`
stays unset, so the space points at `home.elevenmessenger.com` like any
other, and members get passkey backup and "Continue with your Eleven
sign-in".

What that means in practice on a space home has never heard of: **enter
through the invite link, not the root.** `/join/...` does not bounce, so the
first member joins normally and every visit afterwards has a session and
lands in the space. `?stay=1` opens the root without the bounce if you need
it while signed out.

A space that genuinely wants no home server at all — an air-gapped or
fully self-contained deployment — says so explicitly with
`LCHAT_HOME_ORIGIN=none` (or `off`); an *empty* value cannot say it, because
unset has to keep meaning the shared home server. That trades away passkey
backup and sign-in-with-Eleven, so it is a deliberate choice, not the
default: point it at a `home` you run instead if you want those back.

Config lands in the deployment bucket and materializes on the box as
`/data/<host>.config.env`, under the instance's own `/data/<host>.env`
(which wins every conflict). `carlos secrets set` is the sealed variant.

### 7. The first member

Open `/admin#token=…`, use **Invite the first person**, and follow the link
it mints. There is no CLI verb for this on any substrate and there shouldn't
be: the invite secret is generated in the browser and rides the URL
`#fragment`, so the server stores only `{id, claim_hash}` and cannot
reconstruct the link. (`lchat bot provision` takes the same route — it asks
for a fragment minted in the console.) Once someone has joined, the console
hides the form and people are invited from inside the chat.

### Deploying a new version later

```sh
VER=$(git rev-parse --short HEAD)
OUT=/tmp/eleven-ship/linux-amd64 ARCH=amd64 ./deploy/build-linux.sh "$VER"
OUT=/tmp/eleven-ship/linux-arm64 ARCH=arm64 ./deploy/build-linux.sh "$VER"
cd /tmp/eleven-ship && carlos ship -account bab -app eleven -version "$VER" linux-amd64 linux-arm64
carlos promote -account bab -app eleven "$VER" canary/eleven
```

Every instance following that channel picks the new release up on the box's
next adoption pass — measured at roughly 15 seconds from `promote` to the new
`build` in `/api/version`, not the hourly worst case.
`carlos rollback -app eleven <channel> <older-version>` points a channel back.

🤖 **Apps without a web address (2026-12-25).** The bots app has no routes, only
a sidecar per space, so there's nothing to ask for a version. `lchat bot run`
logs its build when it starts, and `ops carloku deploy` reads each sidecar's log
until every one is running the new release and has connected to its space. It
fails, naming them, if any hasn't within 10 minutes. The check is new to the
release it ships: a bot running an older one never logs a build.

🤖 **Edge copies of `/s/` (2026-12-07).** `./deploy/ops carloku deploy` ships
each space release with `--assets /s/` (home's with `--assets /v/`), so the
edges keep copies of the immutable versioned modules. Without them, a cold
chat-page load on a backhaul-routed space sent ~90 module fetches across the
hop at once, and the edge's 64-in-flight cap answered some of them `503
backhaul-busy`, which stops the page booting. Measured on proving: copying
off, 2 of 3 cold loads broke; on, 0 of 8. The edge fills at most 4 files per
app at a time and serves the rest straight through, so a new version's
copies build up over the first few loads. `carlos assets status|purge` and
`carlos instances set-assets <host> off|on` inspect and control it.

### Adding another space

```sh
carlos instances create -app eleven -host <label>.bab.carlos.exciting.io
```

One label, one process, one database, its own admin token. Deleting the
record retires the route and **deliberately leaves the database behind** —
the same data-safety contract as `lchat remove`.

## Honest limits, as of 2026-08-14

- **Per-instance config has no remote door.** `carlos env`/`secrets` are
  per *app*, so every space of `eleven` shares any var set that way.
  Per-route environment bundles exist (`carlos route -host … -environment
  <name>`) but only box-side, and `carlos instances create` has no
  `-environment`. That is the one real gap for a per-space product.
- **Claiming a space's admin token, given that gap.** A space mints its own
  admin token on first boot and logs it — unreachable without the box. The
  CLI-only way to take it over is to set it app-wide, let it land, then
  remove it again: `LCHAT_ADMIN_TOKEN` is *seed-and-override* (an empty env
  var leaves the stored hash alone), so the value survives in the space's
  own database while the bucket stops holding it.

  ```sh
  carlos env set  -app eleven "LCHAT_ADMIN_TOKEN=<minted>"
  carlos env sync -app eleven                    # converges in ~30s
  # verify: GET /api/admin/settings with that bearer answers 200
  carlos env unset -app eleven LCHAT_ADMIN_TOKEN
  carlos env sync  -app eleven
  ```

  Do it while the app has exactly one space: any instance restarting during
  that window adopts the same token. Store the token where the fleet's
  admin tokens live, not in the deployment bucket.
- **Sealed secrets aren't available on this deployment yet.** `carlos
  secrets set` refuses ("this console does not serve one") — no
  `CARLOS_SECRETS_PUBKEY` in the console's environment. Plain `carlos env`
  does deliver (measured: ~30s from `env sync` to a bounced instance), so
  the sealing half is what's missing, not delivery. Nothing in provisioning
  ever mints the keypair, which is why: carlosframework/platform#190. The
  pair for this deployment is minted and waiting to be installed — see
  "Turning sealed secrets on" below.
- **The E2EE story is unchanged and unaffected.** CARLOS moves opaque
  release bytes and per-app config; it never sees thread keys, message
  content, or a member's private key — the server process it runs is the
  same one, holding the same nothing.
- **The bot sidecar can't be staged from off-box yet** — see below. Webhook
  ingest (`lchat hooks run`) is untouched too, and is a different shape
  again: it needs an inbound hostname, so it wants a route of its own
  rather than a co-spawn.
- **`carlos accounts list` and `carlos status -live` are box-local verbs**
  — they open the registry database or want bucket credentials, so from a
  laptop they fail rather than speaking through the console. The app-level
  verbs (`apps`, `ship`, `promote`, `channels`, `env`, `secrets`,
  `instances`) all work signed-in.

## The bot sidecar

CARLOS has a **sidecar co-spawn**, and it is Eleven's own design generalised —
`internal/activator/backend_exec.go` calls its env file "Eleven's
`<host>-bot.env`, renamed". A host has a sidecar iff
`/data/<host>-sidecar.env` exists; the agent execs `<live binary> sidecar run`
under that file right after the instance turns healthy, SIGTERMs it first at
sleep, and restarts a dead one with backoff (2s → 60s, reset after a healthy
minute). Sidecar traffic carries a header that keeps its own long-lived
WebSocket from counting as activity, so the bot can't hold every space awake
— the loop we would otherwise have to solve ourselves.

Our half is done: `lchat sidecar` is a synonym for `lchat bot`, because that
argv is fixed on the platform side. `lchat sidecar run` is the same runtime,
and `bot run` already self-provisions from `LCHAT_INVITE` on first boot, so
no separate provision step is needed. The env file would carry:

```
LCHAT_BASE=https://<host>
LCHAT_SESSION=/data/<host>-bot/session.json
LCHAT_INVITE=<agent invite fragment>            # Claude
LCHAT_ELEVEN_SESSION=/data/<host>-bot/eleven-session.json
LCHAT_ELEVEN_INVITE=<agent invite fragment>     # Eleven
ANTHROPIC_API_KEY=...                           # omit → the deterministic
                                                #   command floor, no model
```

**What blocks it: nothing on CARLOS writes that file**
(carlosframework/platform#192). The activator only
reads it, and config sync refuses the name outright — `internal/appconfig/
syncexec.go`: "`<host>.env` and `<host>-sidecar.env` are other owners' files
and are never candidates". `carlos env set` writes `<host>.config.env`, a
different file that the sidecar never reads. The word "sidecar" does not
appear anywhere in the console, the CLI or the provisioner: there is no verb,
no API route, no bundle name. Staging one today means creating a file on the
box, which is the one thing the platform's own rule says not to do.

So this is a **platform gap to close, not a workaround to find**: a
`carlos instances sidecar -host <h> KEY=VAL…` verb, or a named config bundle
that SyncExec materializes to the sidecar path. Until then the bots are
absent from CARLOS spaces, and that is the honest state.

Three things to settle before turning it on, once it can be:

- **Bots sleep when the space sleeps.** Right for chat (a member's message
  wakes the instance, then the sidecar), but member-bot charters
  (`internal/bot/chartersched.go`) don't fire while hibernating. Decide
  whether bot-bearing spaces hibernate at all.
- **The bot's private key would not survive a move**
  (carlosframework/platform#191). Session files hold the bot's identity, and
  CARLOS's hibernation parks only `*.db` in S3
  (`internal/ops/litestream.go` globs exactly that). An instance rehydrated
  on another box comes back with no session and a spent one-time invite. The
  fix that doesn't wait on the platform is ours: keep bot identities *in* the
  instance database, where replication already reaches.
- **`ANTHROPIC_API_KEY` would sit in the clear** in the deployment bucket
  while sealed secrets are unavailable. Configure `CARLOS_SECRETS_PUBKEY`
  on the console first.

## Turning sealed secrets on (pending, needs box access)

`carlos secrets set` seals client-side against a public key the console
serves, and a host opens the sealed values with the private half. Neither is
minted by provisioning (carlosframework/platform#190), so a fresh deployment
has no sealed path at all — every credential would otherwise live in plain
`carlos env`, i.e. readable in the deployment bucket.

The pair for `carlos.exciting.io` is minted and stored beside the release key
at `~/secrets/carlos-exciting-io/secrets-key.env` (0600), alongside
`release-key.env`. It is the mirror image of that key: the **public** half
only encrypts and can live anywhere (CI, laptops), the **private** half
decrypts and belongs in exactly two places — a secret manager, and every
host's `/etc/carlos/host.env`.

Two placements finish it, both root on the box:

1. **Console** environment: `CARLOS_SECRETS_PUBKEY=<public half>`, then
   restart the console (adoption swaps a symlink; it does not restart
   processes).
2. **Every host's** `/etc/carlos/host.env`: `CARLOS_SECRETS_KEY=<private
   half>`, then restart `carlos-agent`.

Then `carlos secrets set -app eleven KEY=value` seals against the console's
served key with nothing set in your own shell, and the hourly/fast config
loops materialize it on the box.

**Migrate an app's config into the bucket before enabling the key on its
hosts**: once a manifest object exists for an app, the bucket is
authoritative for its env files, so a fully-unset app converges to empty. An
app with no manifest at all is left alone.
