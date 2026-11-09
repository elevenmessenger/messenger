#!/usr/bin/env bash
# 🤖 ops router — restart a router box's lchat-router, gracefully, and prove
# every space still answers.
#
#   ./deploy/ops router restart <box> [--update] [--apply]
#
# The hourly updater swaps the control binary on disk but never restarts the
# router, so router-side fixes (the activator, the mesh) only take effect on
# a restart. A graceful stop drains requests, checkpoints every awake space
# to S3 and releases its lease; on a one-box mesh the spaces are briefly
# unavailable until the new router wakes them (seconds). --update runs an
# update pass first, so the restart lands on the newest published build
# instead of waiting for the hourly timer.
#
# Dry run until --apply. Opening box SSH sessions owes a ledger why-entry.
set -euo pipefail

die() { echo "ops router: $*" >&2; exit 1; }
say() { echo "ops router: $*"; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
BOX="" APPLY="" UPDATE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --update) UPDATE=1; shift ;;
    -h|--help) sed -n '4,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
    -*) die "unknown flag $1" ;;
    *) BOX="$1"; shift ;;
  esac
done
[ "$cmd" = restart ] && [ -n "$BOX" ] || die "usage: ops router restart <box> [--update] [--apply]"

on() { ssh -o ConnectTimeout=15 "$BOX" "$@"; }
say "$BOX: control binary $(on 'sudo -n /opt/lchat/lchat version'), router up since $(on 'systemctl show lchat-router -p ActiveEnterTimestamp --value')"
hosts="$(on '/opt/lchat/lchat instances' | awk 'NR>1 && $2=="instance" {print $1}')"
if [ -z "$APPLY" ]; then
  [ -n "$UPDATE" ] && echo "  would run: sudo -n /opt/lchat/lchat update run"
  echo "  would run: sudo -n /usr/local/sbin/lchat-svc restart lchat-router"
  echo "  then check $(printf '%s\n' "$hosts" | grep -c .) space(s) answer /api/version"
  exit 0
fi
if [ -n "$UPDATE" ]; then
  say "update pass"
  on 'sudo -n /opt/lchat/lchat update run' | grep -E '^update:|FAILED' || true
  say "control binary now $(on 'sudo -n /opt/lchat/lchat version')"
fi
say "restarting lchat-router"
on 'sudo -n /usr/local/sbin/lchat-svc restart lchat-router'
sleep 5
say "router: $(on 'systemctl is-active lchat-router') since $(on 'systemctl show lchat-router -p ActiveEnterTimestamp --value')"
bad=""
for h in $hosts; do
  code=""
  for _ in 1 2 3 4 5 6; do
    code="$(curl -s -o /dev/null -m 30 -w '%{http_code}' "https://$h/api/version" || true)"
    [ "$code" = 200 ] && break; sleep 10
  done
  [ "$code" = 200 ] || bad="$bad $h:$code"
done
[ -z "$bad" ] || die "not answering after the restart:$bad"
say "every space answers ($(printf '%s\n' "$hosts" | grep -c .)). Ledger: ./deploy/ops ledger \"…\""
