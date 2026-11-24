#!/usr/bin/env bash
# 🤖 ops creation — pause or resume self-serve space creation on a router box.
#
#   ./deploy/ops creation status [--box <ssh alias>]
#   ./deploy/ops creation pause  [--box <ssh alias>] [--apply]
#   ./deploy/ops creation resume [--box <ssh alias>] [--apply]
#
# Why this exists (Paul, 2026-11-24): spaces now live on Carloku, but cloud
# still creates new ones on elevenbox through the control daemon (m8d.11ch.at
# was created that way after the 2026-11-10 move). Each one would have to be
# moved by hand later, so creation pauses until cloud provisions on Carloku.
#
# How: every create path — home's "Create a space", demos, claim-create,
# space invites — is cloud calling controld's POST /instances on the box's
# local socket. Stopping AND disabling lchat-control (so a reboot doesn't
# bring it back) is the one switch that needs no secret-bearing env file
# rewritten: cloud.env and control.env both hold secrets that operators
# can't read back, and neither cap has a "0 = closed" value that leaves the
# rest of the file alone. lchat-svc is the operators' allowlisted systemctl.
#
# What else stops while it is paused (all on THIS box only):
#   - deleting a space, materializing a hibernating one, quota/replication/
#     meter-token/AI-bot pushes into a space. For spaces already on Carloku
#     these fail today anyway (controld has no route for them).
#   - the reaper and self-reclaim read stats through controld; a stats error
#     is a skip, never a reclaim (reaper.go), so nothing is deleted.
# What keeps working: billing (Stripe checkout/portal/webhooks), the price
# book, home sign-in and backups, every existing space, `ops canary`
# (canaries use `lchat add-instance` directly). The hourly updater's control
# self-update checks the new binary by running it when controld is down
# (updater.go controlBinaryReports) and leaves a stopped unit stopped.
#
# Members who try to create a space get cloud's "space creation failed"
# answer and can try later.
#
# Opening the box SSH session owes a why-entry in the public access ledger
# (ops ledger).
set -euo pipefail

UNIT="lchat-control"

die() { echo "ops creation: $*" >&2; exit 1; }
say() { echo "ops creation: $*"; }
usage() { sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
BOX="elevenbox" APPLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --box) BOX="${2:-}"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -n "$BOX" ] || die "--box needs an ssh alias"

# state: "<active> <enabled>" for the control unit, read through lchat-svc.
state() {
  local a e
  a="$(ssh "$BOX" "sudo -n /usr/local/sbin/lchat-svc is-active $UNIT" 2>/dev/null || true)"
  e="$(ssh "$BOX" "sudo -n /usr/local/sbin/lchat-svc is-enabled $UNIT" 2>/dev/null || true)"
  echo "${a:-unknown} ${e:-unknown}"
}

report() {
  local s a e
  s="$(state)"; a="${s% *}"; e="${s#* }"
  if [ "$a" = active ]; then
    say "$BOX: space creation is OPEN ($UNIT $a, $e)"
  else
    say "$BOX: space creation is PAUSED ($UNIT $a, $e)"
  fi
}

case "$verb" in
status)
  report
  ;;
pause|resume)
  if [ "$verb" = pause ]; then svc=(disable --now "$UNIT"); want=inactive
  else svc=(enable --now "$UNIT"); want=active; fi
  report
  if [ -z "$APPLY" ]; then
    echo "  would run on $BOX: sudo -n /usr/local/sbin/lchat-svc ${svc[*]}"
    echo "  (dry run — add --apply)"
    exit 0
  fi
  ssh "$BOX" "sudo -n /usr/local/sbin/lchat-svc ${svc[*]}"
  s="$(state)"
  [ "${s% *}" = "$want" ] || die "$BOX: $UNIT is ${s% *} after $verb, expected $want"
  report
  ;;
*) usage ;;
esac
