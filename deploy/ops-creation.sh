#!/usr/bin/env bash
# 🤖 ops creation — pause or resume self-serve space creation, wherever cloud
# runs: on a router box, or as its own Carloku app (eleven-cloud).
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
#     is a skip, never a reclaim (internal/cloud/reaper.go), so nothing is deleted.
# What keeps working: billing (Stripe checkout/portal/webhooks), the price
# book, home sign-in and backups, every existing space, `ops canary`
# (canaries use `lchat add-instance` directly). The hourly updater's control
# self-update checks the new binary by running it when controld is down
# (internal/fleet/updater.go controlBinaryReports) and leaves a stopped unit stopped.
#
# Members who try to create a space get cloud's "space creation failed"
# answer and can try later.
#
# On the Carloku create path (cloud logs "carloku create on";
# docs/cloud-on-carloku.md) controld isn't involved, so stopping it pauses
# nothing. There the switch is cloud's own LCHAT_CLOUD_CREATION_PAUSED=1 env
# line, and pause/resume hand over to `ops cloud carloku creation`, which
# needs Bitwarden (cloud.env holds secrets) and so your own terminal.
#
# Once cloud itself runs on Carloku (`ops carloku service cutover cloud`),
# the switch is the same LCHAT_CLOUD_CREATION_PAUSED line, but in the app's
# environment bundle (`cloud` on eleven-cloud), not a box's env file. That
# line is configuration, not a secret, so it is a plain `carlos env
# set|unset` — no Bitwarden, no SSH — and the platform restarts cloud on the
# change. Which home cloud has is read, not assumed: the public name answers
# with the edge's x-carlos-version header only when Carloku serves it, so a
# rollback to the box flips this verb back with it.
#
# Opening the box SSH session owes a why-entry in the public access ledger
# (ops ledger).
set -euo pipefail

UNIT="lchat-control"
CLOUD_URL="${LCHAT_CLOUD_PUBLIC_URL:-https://cloud.elevenmessenger.com}"
CARLOS_BIN="${CARLOS:-carlos}"
CARLOKU_ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
CLOUD_APP="eleven-cloud" CLOUD_ENV="cloud" PAUSE_KEY="LCHAT_CLOUD_CREATION_PAUSED"

die() { echo "ops creation: $*" >&2; exit 1; }
say() { echo "ops creation: $*"; }
usage() { sed -n '5,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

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

# cloud_logged <text>: this boot of lchat-cloud logged it.
cloud_logged() {
  ssh "$BOX" "id=\$(systemctl show -p InvocationID --value lchat-cloud); [ -n \"\$id\" ] && journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID=\"\$id\" 2>/dev/null | grep -cF '$1'" 2>/dev/null \
    | awk '{ exit !($1 > 0) }'
}

report() {
  local s a e
  if cloud_logged "carloku create on"; then
    if cloud_logged "creation PAUSED"; then say "$BOX: space creation is PAUSED (Carloku path, cloud's LCHAT_CLOUD_CREATION_PAUSED)"
    else say "$BOX: space creation is OPEN (Carloku path)"; fi
    return
  fi
  s="$(state)"; a="${s% *}"; e="${s#* }"
  if [ "$a" = active ]; then
    say "$BOX: space creation is OPEN ($UNIT $a, $e)"
  else
    say "$BOX: space creation is PAUSED ($UNIT $a, $e)"
  fi
}

# ---- cloud on Carloku ---------------------------------------------------------
on_carloku() { curl -fsS --max-time 15 -D - -o /dev/null "$CLOUD_URL/healthz" 2>/dev/null | grep -qi '^x-carlos-version'; }
CB=(--account "$CARLOKU_ACCOUNT" --app "$CLOUD_APP")
bundle_paused() {
  "$CARLOS_BIN" env list "${CB[@]}" --environment "$CLOUD_ENV" 2>/dev/null | awk -v k="$PAUSE_KEY" '$1 == k {print $2}' | grep -qx 1
}
carloku_report() {
  if bundle_paused; then say "$CLOUD_URL is on Carloku ($CLOUD_APP): space creation is PAUSED (bundle '$CLOUD_ENV' $PAUSE_KEY=1)"
  else say "$CLOUD_URL is on Carloku ($CLOUD_APP): space creation is OPEN (no $PAUSE_KEY in bundle '$CLOUD_ENV')"; fi
}
carloku_switch() {
  local cmd
  if [ "$verb" = pause ]; then cmd=(env set "${CB[@]}" --no-prompt --environment "$CLOUD_ENV" "$PAUSE_KEY=1")
  else cmd=(env unset "${CB[@]}" --no-prompt --environment "$CLOUD_ENV" "$PAUSE_KEY"); fi
  carloku_report
  if [ -z "$APPLY" ]; then
    echo "  would run: carlos ${cmd[*]}   (the platform restarts cloud on the change)"
    echo "  (dry run — add --apply)"
    exit 0
  fi
  if [ "$verb" = pause ] && bundle_paused; then say "already paused"; exit 0; fi
  if [ "$verb" = resume ] && ! bundle_paused; then say "already open"; exit 0; fi
  "$CARLOS_BIN" "${cmd[@]}" >/dev/null
  if [ "$verb" = pause ]; then bundle_paused || die "the bundle doesn't read back paused"
  else ! bundle_paused || die "the bundle still reads paused"; fi
  carloku_report
}

case "$verb" in
status)
  if on_carloku; then carloku_report; exit 0; fi
  report
  ;;
pause|resume)
  if on_carloku; then carloku_switch; exit 0; fi
  if cloud_logged "carloku create on"; then
    say "$BOX: cloud creates on Carloku — the switch is cloud's env, not controld"
    exec "$(dirname "$0")/ops-cloud.sh" carloku creation "$verb" ${APPLY:+--apply}
  fi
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
