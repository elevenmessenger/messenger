#!/usr/bin/env bash
# 🤖 ops carloku — ship Eleven to its Carloku apps (console.carloku.com,
# account `eleven`). The CARLOS half of the release story, beside the
# signed-feed `publish`/`ship` that still drives the router boxes until every
# space has moved (docs/carlos-deploy.md).
#
#   ./deploy/ops carloku deploy [app] [--label "one line"]
#   ./deploy/ops carloku status [app]
#   ./deploy/ops carloku bots   [app] --space <host> [--bots-app <a>] [--place fleet/<f>]   (LCHAT_ADMIN_TOKEN=<the space's>)
#   ./deploy/ops carloku bots-limit [app] [--apply]   (ask for a day between restarts; dry run until --apply)
#   ./deploy/ops carloku fleet  <verb> …   (our own boxes as a Carloku fleet — ops-carloku-fleet.sh)
#   ./deploy/ops carloku service <verb> <svc> …   (a sibling service onto its own app — ops-carloku-service.sh)
#   ./deploy/ops carloku status-site <verb> …      (the status site's own app — ops-carloku-status.sh)
#   ./deploy/ops carloku ai <status|probe|switch|rollback> …  (the bots' model provider — ops-carloku-ai.sh)
#
# app defaults to `proving`, the throwaway proving-ground space.
#
# On CARLOS a channel is just a pointer and `edge` IS production — Eleven's
# apps never get a pipeline (no `carlos pipeline init`), so there's no
# promote ladder and no bake window: deploy = build, ship, point edge at it,
# watch every route serve it, and every sidecar run it. Boxes adopt a promoted release within minutes.
#
# Why not plain `carlos deploy`: it ships ONE artifact, and Eleven runs on
# both arm64 (the shared Carloku fleet) and amd64 (our own boxes, once they
# join as a fleet), so each release carries both. And its watch reads the
# edge's X-Carlos-Version header, which the edge stamps from the route row
# before the process restarts — this reads /api/version's `build` from the
# process itself (the same proof `lchat deploy` health-checks against).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
# Throwaway apps may take a branch build (like a pinned canary); every other
# app ships landed main only — the same rule as `ops publish`.
SCRATCH_APPS="${CARLOKU_SCRATCH_APPS:-proving proving-bots}"

die() { echo "ops carloku: $*" >&2; exit 1; }
usage() { sed -n '7,16p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$cmd" = fleet ] && exec "$here/ops-carloku-fleet.sh" "$@"
[ "$cmd" = service ] && exec "$here/ops-carloku-service.sh" "$@"
[ "$cmd" = status-site ] && exec "$here/ops-carloku-status.sh" "$@"
[ "$cmd" = ai ] && exec "$here/ops-carloku-ai.sh" "$@"
APP="proving" LABEL="" SPACE="" BOTS_APP="" PLACE="" NEW="" APPLY=""
[ "$cmd" = bots-limit ] && APP=eleven-bots
while [ $# -gt 0 ]; do
  case "$1" in
    --no-instance-yet) NEW=1; shift ;;  # ops carloku service app: a brand-new app
    --apply) [ "$cmd" = bots-limit ] || usage; APPLY=1; shift ;;
    --label) LABEL="${2:-}"; shift 2 ;;
    --space) SPACE="${2:-}"; shift 2 ;;
    --bots-app) BOTS_APP="${2:-}"; shift 2 ;;
    --place) PLACE="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) APP="$1"; shift ;;
  esac
done

# CARLOS names the binary when the one on PATH is the wrong one — e.g. a
# Homebrew release older than the verbs used here (sidecars, fleets) shadowing
# a fresh source build in ~/bin. Every `carlos` below goes through it.
CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }
command -v "$CARLOS_BIN" >/dev/null || die "the carlos CLI is required: brew install carlosframework/tap/carlos (or CARLOS=/path/to/carlos)"
C=(--account "$ACCOUNT" --app "$APP")

# Which Go package an app ships, and how a deploy proves its process runs the
# new build. Spaces (and the lchat-mode services, which run the lchat binary
# with LCHAT_SERVICE set in their bundle) report it at /api/version; the
# sibling services answer GET /healthz with "ok <build>" — the same path their
# apps are created with as --build-probe (ops carloku service app).
PKG=./cmd/lchat PROBE=version
case "$APP" in
  eleven-push)    PKG=./push;   PROBE=healthz ;;
  eleven-home)    PKG=./home;   PROBE=healthz ;;
  eleven-connect) PKG=./broker; PROBE=healthz ;;
  eleven-status)  PKG=./status; PROBE=healthz ;;
  eleven-links|eleven-fetch|eleven-cloud|eleven-tunnel|eleven-admin) PROBE=healthz ;;
esac

# 🤖 The folder of immutable, content-versioned static files the edge may keep
# copies of near visitors (CARLOS `--assets`). A space's chat page imports ~90
# modules from /s/<ver>/; without copies every one crosses the backhaul hop on
# a cold load, and a burst that size trips the edge's 64-in-flight cap (503
# backhaul-busy) and kills the page's boot. Home serves the same scheme under
# /v/ (its /s/ is the invite page). Only these two: the lchat-mode services
# (tunnel especially, which forwards relay hosts to members' own servers) must
# never have a path cached. The edge fetches copies with no cookies and
# Accept-Encoding: identity, and keeps only a current-version response
# (max-age=31536000) — an old version answers no-cache, which it refuses.
ASSETS=()
case "$APP" in
  eleven-home) ASSETS=(--assets /v/) ;;
  *-bots) ;;
  *) if [ "$PKG" = ./cmd/lchat ] && [ "$PROBE" = version ]; then ASSETS=(--assets /s/); fi ;;
esac
# 🤖 How long a bot runs before Carloku stops it and starts it again, whatever
# it's doing. Always given: left out, it's an hour, and --no-hibernate doesn't
# change that. 0 also means an hour, so it can't be turned off. It's there for a
# worker that has got stuck, which is worth keeping, so a day and not a year.
# This is what we ask for. On 26 December 2026 Carloku still stopped the bots
# every hour (docs/carlos-deploy.md).
BOTS_MAX_RUN=24h
# sidecar_policy <bots app>: the app's settings for every bot. The whole set
# each time, because one that's left out can go back to its default.
sidecar_policy() { carlos sidecars enable -account "$ACCOUNT" -app "$1" -args "bot run" -no-hibernate -max-run "$BOTS_MAX_RUN" -channel edge; }

running_build() {  # running_build <host> — the build the process itself reports
  if [ "$PROBE" = healthz ]; then
    curl -fsS --max-time 10 "https://$1/healthz" 2>/dev/null | sed -n 's/^ok \([^ ]*\).*/\1/p' | head -1
  else
    curl -fsS --max-time 10 "https://$1/api/version" 2>/dev/null | sed -n 's/.*"build":"\([^"]*\)".*/\1/p'
  fi
}

# hosts: the app's instance routes, one per line. A fleet-placed app's routes
# are KIND "forward" and its REGION is two words ("fleet eleven"), so match the
# kind by value, not column; the "(routes on this deployment's own box …)"
# footer never matches.
hosts() { carlos routes "${C[@]}" 2>/dev/null | awk 'NR>1 { for (i = 2; i <= NF; i++) if ($i == "instance" || $i == "forward") { print $1; break } }'; }

# 🤖 sidecars: the app's processes nobody can dial, one per line (a bot per
# space). It fails when the list can't be read, so that never looks like none.
sidecars() {
  local out
  out="$(carlos sidecars ls "${C[@]}" 2>/dev/null)" || return 1
  printf '%s\n' "$out" | awk 'NR>1 && NF {print $1}'
}
# sidecar_build <name>: the build it's running, once it's also connected to its
# space. A sidecar has no address to ask and CARLOS doesn't list its version,
# so its own log says: `lchat bot run` logs its build first (internal/bot/cmd.go).
# Only what follows the last stop or restart counts, so a line from an earlier
# run never does.
sidecar_build() {
  carlos sidecars logs "${C[@]}" "$1" 2>/dev/null | awk '
    / \[platform\] .*(worker exited|sidecar restarted)/ { build = ""; up = 0 }
    match($0, / bot run: build [^ ]+/) { build = substr($0, RSTART + 16, RLENGTH - 16); up = 0 }
    / connected to https:/ { up = 1 }
    END { if (up) print build }'
}

case "$cmd" in
status)
  carlos channels "${C[@]}"
  echo
  carlos routes "${C[@]}"
  ;;

deploy)
  [ -z "$(git -C "$root" status --porcelain)" ] || die "working tree is dirty — a release version names a commit, so ship a clean tree"
  case " $SCRATCH_APPS " in
    *" $APP "*) ;;
    *)
      git -C "$root" fetch -q origin main 2>/dev/null || echo "ops carloku: warning: could not fetch origin/main" >&2
      git -C "$root" merge-base --is-ancestor HEAD origin/main \
        || die "$APP ships landed main only (branch builds go to a scratch app: $SCRATCH_APPS)" ;;
  esac
  VER="$(git -C "$root" rev-parse --short HEAD)"
  [ -n "$LABEL" ] || LABEL="$(git -C "$root" log -1 --format=%s)"

  # Versions are immutable on CARLOS: re-shipping one is a no-op only for
  # identical bytes. Builds differ by path across worktrees, so a version
  # already shipped is promoted as-is rather than rebuilt.
  if carlos releases "${C[@]}" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$VER"; then
    echo "ops carloku: $VER is already shipped to $APP — promoting it"
  else
    TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
    for arch in arm64 amd64; do
      (cd "$root" && OUT="$TMP/linux-$arch" ARCH="$arch" PKG="$PKG" ./deploy/build-linux.sh "$VER" >/dev/null)
    done
    ship() { carlos ship "${C[@]}" ${ASSETS[@]+"${ASSETS[@]}"} --version "$VER" --label "$LABEL" --message "$LABEL" --no-prompt "$@" "$TMP/linux-arm64" "$TMP/linux-amd64"; }
    # 🤖 CARLOS refuses a release whose Go main package differs from the
    # app's last one. #1800 moved lchat's main from the module root to
    # cmd/lchat, so each lchat app's first ship after it trips that guard
    # once. Accept exactly that rename (old "lchat", new "lchat/cmd/lchat");
    # any other program change still stops here.
    if ship 2>"$TMP/ship.err"; then
      cat "$TMP/ship.err" >&2
    else
      cat "$TMP/ship.err" >&2
      if grep -q "this artifact is lchat/cmd/lchat; .*releases are lchat (" "$TMP/ship.err"; then
        echo "ops carloku: $APP last shipped the pre-#1800 main package (lchat); accepting the move to lchat/cmd/lchat" >&2
        ship --program-change
      else
        exit 1
      fi
    fi
  fi
  carlos promote "${C[@]}" --message "$LABEL" --no-prompt "$VER" edge

  # Watch every instance route serve the new build. A sleeping instance wakes
  # for the request (on the OLD build if adoption hasn't landed yet — the
  # adopt pass restarts it). The first proving deploy adopted ~3 minutes
  # after promote on the shared fleet, so allow 10.
  # Nothing to check must not read as success (it did, silently, once fleet
  # routes turned "forward"). An app without an address, like the bots, has
  # sidecars instead, and each of those is checked too.
  HOSTS="$(hosts)"
  SIDECARS="$(sidecars)" || die "$APP has $VER on edge, but its sidecars couldn't be listed (carlos sidecars ls ${C[*]}), so nothing was checked running"
  if [ -n "$NEW" ] && [ -z "$HOSTS$SIDECARS" ]; then
    echo "ops carloku: $APP has $VER on edge and no instance yet, so nothing was checked running"
    exit 0
  fi
  [ -n "$HOSTS$SIDECARS" ] || die "$APP: no instance routes or sidecars found to watch (carlos routes ${C[*]}) — check by hand that it serves $VER"
  fail=0
  for h in $HOSTS; do
    printf 'ops carloku: %s ' "$h"
    deadline=$(( $(date +%s) + 600 ))
    until [ "$(running_build "$h")" = "$VER" ]; do
      [ "$(date +%s)" -lt "$deadline" ] || { echo "— NOT serving $VER after 10m (carlos logs ${C[*]} --host $h)"; fail=1; continue 2; }
      printf '.'; sleep 10
    done
    echo "— live on $VER"
  done
  deadline=$(( $(date +%s) + ${CARLOKU_SIDECAR_WAIT:-600} ))
  for s in $SIDECARS; do
    printf 'ops carloku: %s ' "$s"
    until now="$(sidecar_build "$s")"; [ "$now" = "$VER" ]; do
      [ "$(date +%s)" -lt "$deadline" ] || { echo "— NOT running $VER (its log says ${now:-no build}): carlos sidecars logs ${C[*]} $s"; fail=1; continue 2; }
      printf '.'; sleep "${CARLOKU_SIDECAR_POLL:-10}"
    done
    echo "— running $VER, connected to its space"
  done
  [ "$fail" = 0 ] || die "$APP isn't on $VER everywhere. Undo: carlos rollback ${C[*]} --no-prompt edge"
  echo "ops carloku: $APP is on $VER (edge). Undo: carlos rollback ${C[*]} --no-prompt edge"
  ;;

bots)
  # Give a space its Eleven bot (the Claude bot is retired, docs/bots.md
  # § Retired identities). The bot runs as a sidecar of a
  # SEPARATE bots app (default "<app>-bots"), never of the space's own app:
  # that app's config bundle is read only by bot sidecars, so the
  # ANTHROPIC_API_KEY and the one-time invites never reach a chat server
  # (AGENTS.md, bots: "the server process never holds a bot key"). One
  # sidecar per space, named for the space's first label; each bot derives
  # its space URL, session paths (its own replicated DB) and invite keys from
  # that name (internal/bot/sidecar_carlos.go). Needs the space's admin token in
  # LCHAT_ADMIN_TOKEN (it mints the invites); ANTHROPIC_API_KEY, if set,
  # lands in the bots app's bundle.
  #
  #   ./deploy/ops carloku bots <app> --space <host> [--bots-app <a>] [--place fleet/<f>]
  #
  # --place is honoured only when the bots app is first created — a Carloku
  # app's placement can never change afterwards.
  [ -n "${LCHAT_ADMIN_TOKEN:-}" ] || die "set LCHAT_ADMIN_TOKEN to the space's admin token (it mints the bots' invites)"
  [ -n "$SPACE" ] || die "name the space: --space <host> (one of: $(hosts | tr '\n' ' '))"
  BOTS_APP="${BOTS_APP:-$APP-bots}"
  label="${SPACE%%.*}"; domain="${SPACE#*.}"
  key="$(printf '%s' "$label" | tr 'a-z-' 'A-Z_')"
  B=(--account "$ACCOUNT" --app "$BOTS_APP")
  carlos help 2>&1 | grep -qw sidecars || die "this carlos ($("$CARLOS_BIN" version 2>/dev/null)) has no sidecars verb — CARLOS=/path/to/a newer build"

  # 1. The bots app, its release, its sidecar policy.
  if ! carlos channels "${B[@]}" >/dev/null 2>&1; then
    carlos apps create --account "$ACCOUNT" --app "$BOTS_APP" ${PLACE:+--place "$PLACE"}
  fi
  "$here/ops-carloku.sh" deploy "$BOTS_APP" --no-instance-yet --label "bots for $APP"
  sidecar_policy "$BOTS_APP"

  # 2. Its config: the space domain (plain), the model key and this space's
  #    one-time invites (sealed). Shared by every bot sidecar of the app, and
  #    by nothing else.
  # A space that already has its sidecar keeps its bots: minting fresh
  # invites here would only add unclaimed bot members to the space (the
  # running sidecar has already spent its own). Refresh the shared settings
  # — a new model key reaches the sidecar by config sync — and stop.
  if carlos sidecars ls -account "$ACCOUNT" -app "$BOTS_APP" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$label"; then
    carlos env set "${B[@]}" "LCHAT_SPACE_DOMAIN=$domain"
    [ -n "${ANTHROPIC_API_KEY:-}" ] && carlos secrets set "${B[@]}" "ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY"
    echo "ops carloku: $SPACE already has its bots ($label on $BOTS_APP) — settings refreshed, no new invites"
    exit 0
  fi
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  (cd "$root" && go build -o "$TMP/lchat" ./cmd/lchat)
  inv_eleven="$("$TMP/lchat" bot invite -base "https://$SPACE" Eleven)"
  carlos env set "${B[@]}" "LCHAT_SPACE_DOMAIN=$domain"
  carlos secrets set "${B[@]}" "LCHAT_ELEVEN_INVITE_$key=$inv_eleven" \
    ${ANTHROPIC_API_KEY:+"ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY"}
  unset inv_eleven

  # 3. The space's bot sidecar.
  if ! carlos sidecars ls -account "$ACCOUNT" -app "$BOTS_APP" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$label"; then
    carlos sidecars create -account "$ACCOUNT" -app "$BOTS_APP" -channel edge "$label"
  fi

  echo "ops carloku: waiting for ${label}'s bot to claim its invite..."
  deadline=$(( $(date +%s) + 600 ))
  until [ "$(carlos sidecars logs -account "$ACCOUNT" -app "$BOTS_APP" "$label" 2>/dev/null | grep -c "connected to https://$SPACE")" -ge 1 ]; do
    [ "$(date +%s)" -lt "$deadline" ] || die "$label didn't connect in 10m — carlos sidecars logs -app $BOTS_APP $label (the invites stay sealed so a retry can still claim them)"
    printf '.'; sleep 10
  done
  echo
  carlos secrets unset "${B[@]}" "LCHAT_ELEVEN_INVITE_$key"
  echo "ops carloku: $SPACE has its bot ($label on $BOTS_APP); invite spent and unset."
  ;;

bots-limit)
  # A bots app made before BOTS_MAX_RUN was given has Carloku's default, an
  # hour. This gives it ours, and touches no sidecar, secret or release.
  case "$APP" in *-bots) ;; *) die "'$APP' isn't a bots app (they end in -bots)" ;; esac
  names="$(sidecars)" || die "can't list $APP's bots"
  [ -n "$names" ] || die "$APP has no bots"
  echo "ops carloku: would ask Carloku to let $APP's bots ($(echo $names)) run up to $BOTS_MAX_RUN. On 26 December 2026 it still stopped them every hour after this was set"
  if [ -z "$APPLY" ]; then echo "Dry run. Add --apply."; exit 0; fi
  sidecar_policy "$APP"
  echo "ops carloku: asked. Carloku doesn't show the limit, so look again in two hours: if it worked, this lists no restarts by then"
  echo "  carlos logs ${C[*]} --stream platform --since 90m"
  echo "Undo: carlos sidecars enable -account $ACCOUNT -app $APP -args \"bot run\" -no-hibernate -max-run 1h -channel edge"
  ;;

*) usage ;;
esac
