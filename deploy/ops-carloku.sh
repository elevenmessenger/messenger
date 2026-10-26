#!/usr/bin/env bash
# 🤖 ops carloku — ship Eleven to its Carloku apps (console.carloku.com,
# account `eleven`). The CARLOS half of the release story, beside the
# signed-feed `publish`/`ship` that still drives the router boxes until every
# space has moved (docs/carlos-deploy.md).
#
#   ./deploy/ops carloku deploy [app] [--label "one line"]
#   ./deploy/ops carloku status [app]
#   ./deploy/ops carloku bots   [app]      (LCHAT_ADMIN_TOKEN=<the space's>)
#   ./deploy/ops carloku fleet  <verb> …   (our own boxes as a Carloku fleet — ops-carloku-fleet.sh)
#
# app defaults to `proving`, the throwaway proving-ground space.
#
# On CARLOS a channel is just a pointer and `edge` IS production — Eleven's
# apps never get a pipeline (no `carlos pipeline init`), so there's no
# promote ladder and no bake window: deploy = build, ship, point edge at it,
# watch every route serve it. Boxes adopt a promoted release within minutes.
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
SCRATCH_APPS="${CARLOKU_SCRATCH_APPS:-proving}"

die() { echo "ops carloku: $*" >&2; exit 1; }
usage() { sed -n '7,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$cmd" = fleet ] && exec "$here/ops-carloku-fleet.sh" "$@"
APP="proving" LABEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --label) LABEL="${2:-}"; shift 2 ;;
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

# hosts: the app's instance routes, one per line.
hosts() { carlos routes "${C[@]}" 2>/dev/null | awk 'NR>1 && $2=="instance" {print $1}'; }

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
      (cd "$root" && OUT="$TMP/linux-$arch" ARCH="$arch" ./deploy/build-linux.sh "$VER" >/dev/null)
    done
    carlos ship "${C[@]}" --version "$VER" --label "$LABEL" "$TMP/linux-arm64" "$TMP/linux-amd64"
  fi
  carlos promote "${C[@]}" "$VER" edge

  # Watch every instance route serve the new build. A sleeping instance wakes
  # for the request (on the OLD build if adoption hasn't landed yet — the
  # adopt pass restarts it). The first proving deploy adopted ~3 minutes
  # after promote on the shared fleet, so allow 10.
  fail=0
  for h in $(hosts); do
    printf 'ops carloku: %s ' "$h"
    deadline=$(( $(date +%s) + 600 ))
    until [ "$(curl -fsS --max-time 10 "https://$h/api/version" 2>/dev/null | sed -n 's/.*"build":"\([^"]*\)".*/\1/p')" = "$VER" ]; do
      [ "$(date +%s)" -lt "$deadline" ] || { echo "— NOT serving $VER after 10m (carlos logs ${C[*]} --host $h)"; fail=1; continue 2; }
      printf '.'; sleep 10
    done
    echo "— live on $VER"
  done
  [ "$fail" = 0 ] || exit 1
  echo "ops carloku: $APP is on $VER (edge). Undo: carlos rollback ${C[*]} edge"
  ;;

bots)
  # Give the app's (one) space its Claude + Eleven bots, as a CARLOS sidecar:
  # a worker that runs `lchat bot run` from the app's own release, holds the
  # bots' keys in its OWN database (replicated by the platform, restored
  # wherever it wakes — the "<db>#<name>" session paths), and only ever dials
  # out to the space. Needs the space's admin token in LCHAT_ADMIN_TOKEN, to
  # mint the two one-time agent invites.
  #
  # Two platform limits shape this, both filed rather than worked around:
  #   - a sidecar can't yet bind its own config bundle, so its config is the
  #     APP's — which the space's server process reads too. That rules out
  #     ANTHROPIC_API_KEY (bots stay on the deterministic command floor) and
  #     more than one space per app (LCHAT_BASE names one space).
  #   - the bot's websocket reaches the space through the public edge, so it
  #     counts as activity: a space with bots doesn't hibernate (true on our
  #     router boxes today too — docs/planet-scale.md).
  [ -n "${LCHAT_ADMIN_TOKEN:-}" ] || die "set LCHAT_ADMIN_TOKEN to the space's admin token (it mints the bots' invites)"
  [ -z "${ANTHROPIC_API_KEY:-}" ] || die "refusing ANTHROPIC_API_KEY: a sidecar's config is app-wide today, so the space's server would hold it too"
  spaces="$(hosts)"   # (no mapfile: macOS still ships bash 3.2)
  n="$(printf '%s\n' "$spaces" | grep -c . || true)"
  [ "$n" = 1 ] || die "$APP has $n spaces — bots need exactly one until sidecars get their own config bundle"
  space="$spaces"
  name="${space%%.*}-bots"

  carlos help 2>&1 | grep -qw sidecars || die "this carlos ($("$CARLOS_BIN" version 2>/dev/null)) has no sidecars verb — CARLOS=/path/to/a newer build"
  carlos sidecars enable -account "$ACCOUNT" -app "$APP" -args "bot run" -no-hibernate -channel edge
  if ! carlos sidecars ls -account "$ACCOUNT" -app "$APP" 2>/dev/null | grep -qw "$name"; then
    carlos sidecars create -account "$ACCOUNT" -app "$APP" -channel edge "$name"
  fi
  sh="$(carlos sidecars ls -account "$ACCOUNT" -app "$APP" -long 2>/dev/null | grep -o "$name\.[a-z0-9.-]*sidecar\.internal" | head -1)"
  [ -n "$sh" ] || die "couldn't read the sidecar's host back (carlos sidecars ls -app $APP -long)"
  db="/data/$sh.db"

  # Invites are minted with this checkout's own lchat (the same HKDF walk the
  # sidecar redeems with), then sealed; they're one-time, and unset below
  # once both identities have claimed them. The sidecar runs the APP's
  # release, so `ops carloku deploy` a build with "<db>#<name>" session
  # support (internal/client/sessiondb.go) first.
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  (cd "$root" && go build -o "$TMP/lchat" .)
  inv_claude="$("$TMP/lchat" bot invite -base "https://$space" Claude)"
  inv_eleven="$("$TMP/lchat" bot invite -base "https://$space" Eleven)"
  carlos env set "${C[@]}" "LCHAT_BASE=https://$space" \
    "LCHAT_SESSION=$db#Claude" "LCHAT_ELEVEN_SESSION=$db#Eleven"
  carlos secrets set "${C[@]}" "LCHAT_INVITE=$inv_claude" "LCHAT_ELEVEN_INVITE=$inv_eleven"
  unset inv_claude inv_eleven

  echo "ops carloku: waiting for $name to claim its invites…"
  deadline=$(( $(date +%s) + 600 ))
  # Both identities log "connected to <base>" once their session exists.
  until [ "$(carlos sidecars logs -account "$ACCOUNT" -app "$APP" "$name" 2>/dev/null | grep -c "connected to https://$space")" -ge 2 ]; do
    [ "$(date +%s)" -lt "$deadline" ] || die "$name didn't connect in 10m — carlos sidecars logs -app $APP $name (the invites stay sealed so a retry can still claim them)"
    printf '.'; sleep 10
  done
  echo
  carlos secrets unset "${C[@]}" LCHAT_INVITE LCHAT_ELEVEN_INVITE
  echo "ops carloku: $space has its bots ($sh); invites spent and unset."
  ;;

*) usage ;;
esac
