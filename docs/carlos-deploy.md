# 🤖 Deploying Eleven on CARLOS

> How Eleven ships to a [CARLOS](https://github.com/carlosframework/platform)
> deployment, and the exact commands that put the first space live on
> `carlos.exciting.io` (2026-08-14). Everything here is `carlos` CLI —
> **no SSH, no AWS console, no box surgery**, which is the platform's own
> standing rule for day-to-day administration.
>
> This is a *second* home for the server, beside the fleet described in
> `docs/instance-router.md` / `docs/planet-scale.md`. Nothing about the
> existing router boxes changes; CARLOS is another substrate the same
> binary runs on.

## What CARLOS asks of the binary

A CARLOS **binary app** must:

- accept `-socket <path>` and serve HTTP on that unix socket (the agent
  spawns exec-backed instances as `<bin> --socket <sock> --db <db>`),
- accept `-db <path>` for its database,
- answer `GET /healthz` with 200 within 10s of exec (`carlos vet -boot`
  enforces it; the activator health-gates a woken instance on the same
  socket).

Eleven already had `-socket` and `-db` — they are how the instance router
fronts an instance. `/healthz` was added for CARLOS (`main.go`,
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
- **Sealed secrets aren't available on this deployment.** `carlos secrets
  set` refuses ("this console does not serve one") — no
  `CARLOS_SECRETS_PUBKEY` in the console's environment. Plain `carlos env`
  does deliver (measured: ~30s from `env sync` to a bounced instance), so
  the sealing half is what's missing, not delivery.
- **The E2EE story is unchanged and unaffected.** CARLOS moves opaque
  release bytes and per-app config; it never sees thread keys, message
  content, or a member's private key — the server process it runs is the
  same one, holding the same nothing.
- **Sidecars aren't placed yet.** Bots (`lchat bot run`) and webhook
  ingest (`lchat hooks run`) are separate long-running processes; on the
  fleet they're systemd units per instance. On CARLOS they'd want the
  `command` capability (a subcommand other than the default) — designed
  for, not done here.
- **`carlos accounts list` and `carlos status -live` are box-local verbs**
  — they open the registry database or want bucket credentials, so from a
  laptop they fail rather than speaking through the console. The app-level
  verbs (`apps`, `ship`, `promote`, `channels`, `env`, `secrets`,
  `instances`) all work signed-in.
