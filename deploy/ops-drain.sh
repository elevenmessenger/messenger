#!/usr/bin/env bash
# 🤖 ops drain — take a router box out of the mesh cleanly, data kept.
#
#   ./deploy/ops drain <box> [--apply]
#
# For retiring a box from Eleven's own mesh (first use: kepler, before its
# reinstall as a Carloku fleet box). A graceful router stop IS the drain
# (internal/fleet/mesh.go: activatorSvc.shutdown deletes the box's heartbeat FIRST, then
# checkpoints every awake space to S3 and releases its lease), so the
# surviving boxes own every space at once and the next request wakes it there
# from the same S3 copy — nothing is copied. Members of a space that was awake
# on the drained box may see one short retry while its lease is released.
#
# Dry run until --apply:
#   1. shows what the box holds (instances, awake/asleep from the mesh stats);
#   2. --apply: disable --now lchat-router (the drain), lchat-control and
#      lchat-tunnel, so a reboot doesn't bring them back;
#   3. checks the box's heartbeat is gone from S3 and every space it had
#      answers through DNS (now served by the remaining box).
# Undo (before a reinstall): enable --now the same three units.
#
# Opening box SSH sessions owes a ledger why-entry (ops ledger).
set -euo pipefail

BUCKET="${LCHAT_HIBERNATE_BUCKET:-eleven-prod-instances-427880590669}"
PREFIX="${LCHAT_HIBERNATE_PREFIX:-prod}"
REGION="${LCHAT_HIBERNATE_REGION:-eu-west-1}"
AWS_PROFILE_NAME="${LCHAT_DRAIN_AWS_PROFILE:-eleven-dev}"
UNITS="lchat-router lchat-control lchat-tunnel"

die() { echo "ops drain: $*" >&2; exit 1; }
say() { echo "ops drain: $*"; }

BOX="" APPLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    -h|--help) sed -n '4,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
    -*) die "unknown flag $1" ;;
    *) BOX="$1"; shift ;;
  esac
done
[ -n "$BOX" ] || die "usage: ops drain <box> [--apply]"

aws_() {
  if [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then aws --region "$REGION" "$@"
  else aws --profile "$AWS_PROFILE_NAME" --region "$REGION" "$@"; fi
}

# The box's mesh identity is its peer URL, base64'd into the heartbeat key.
hosts="$(ssh "$BOX" "sudo -n /opt/lchat/lchat instances" | awk 'NR>1 && $2=="instance" {print $1}')"
[ -n "$hosts" ] || die "$BOX lists no instances (sudo -n /opt/lchat/lchat instances)"
say "$BOX holds $(printf '%s\n' "$hosts" | grep -c .) space route(s):"
printf '%s\n' "$hosts" | sed 's/^/  /'
say "mesh members now:"
for k in $(aws_ s3 ls "s3://$BUCKET/$PREFIX/mesh/members-stats/" | awk '{print $4}'); do
  pad="$k"; while [ $(( ${#pad} % 4 )) -ne 0 ]; do pad="$pad="; done   # the key is unpadded base64
  printf '  %s %s\n' "$(printf '%s' "$pad" | base64 -D 2>/dev/null || printf '%s' "$pad" | base64 -d)" "$(aws_ s3 cp "s3://$BUCKET/$PREFIX/mesh/members-stats/$k" - 2>/dev/null)"
done

if [ -z "$APPLY" ]; then
  for u in $UNITS; do echo "  would run on $BOX: sudo -n /usr/local/sbin/lchat-svc disable --now $u"; done
  say "dry run — add --apply to drain"
  exit 0
fi

# Keys of every heartbeat before the drain, to see which one disappears.
before="$(aws_ s3 ls "s3://$BUCKET/$PREFIX/mesh/members/" | awk '{print $4}' | sort)"
for u in $UNITS; do
  say "disable --now $u on $BOX"
  ssh "$BOX" "sudo -n /usr/local/sbin/lchat-svc disable --now $u"
done

say "waiting for $BOX's heartbeat to leave the mesh…"
deadline=$(( $(date +%s) + 300 ))
until [ "$(aws_ s3 ls "s3://$BUCKET/$PREFIX/mesh/members/" | awk '{print $4}' | sort | grep -c .)" -lt "$(printf '%s\n' "$before" | grep -c .)" ]; do
  [ "$(date +%s)" -lt "$deadline" ] || die "a heartbeat is still there after 5m — check: journalctl -u lchat-router on $BOX (undo: lchat-svc enable --now lchat-router)"
  printf '.'; sleep 10
done; echo
say "mesh members after:"
aws_ s3 ls "s3://$BUCKET/$PREFIX/mesh/members/" | awk '{print "  "$4}'

say "every space $BOX held answers through DNS:"
fail=0
for h in $hosts; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "https://$h/api/version" || true)"
  [ "$code" = 200 ] || fail=1
  printf '  %-30s %s\n' "$h" "$code"
done
[ "$fail" = 0 ] || die "some spaces didn't answer 200 — they may be mid-wake; re-check, or undo: lchat-svc enable --now $UNITS on $BOX"
say "$BOX is drained. Undo before a reinstall: lchat-svc enable --now $UNITS. Ledger: ./deploy/ops ledger \"drained $BOX\""
