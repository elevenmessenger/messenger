#!/usr/bin/env bash
# 🤖 ops carloku — ship Eleven to its Carloku apps (console.carloku.com,
# account `eleven`). The CARLOS half of the release story, beside the
# signed-feed `publish`/`ship` that still drives the router boxes until every
# space has moved (docs/carlos-deploy.md).
#
#   ./deploy/ops carloku deploy [app] [--label "one line"]
#   ./deploy/ops carloku status [app]
#
# app defaults to `proving`, the throwaway proving-ground space.
#
# On CARLOS a channel is just a pointer and `edge` IS production — Eleven's
# apps never get a pipeline (no `carlos pipeline init`), so there's no
# promote ladder and no bake window: deploy = build, ship, point edge at it,
# watch every route serve it. Boxes adopt a promoted release within seconds.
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
usage() { sed -n '7,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
APP="proving" LABEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --label) LABEL="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) APP="$1"; shift ;;
  esac
done

command -v carlos >/dev/null || die "the carlos CLI is required: brew install carlosframework/tap/carlos"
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

*) usage ;;
esac
