#!/usr/bin/env bash
# 🤖 ops retire — take a space out of service for good, data kept.
#
#   ./deploy/ops retire <host> [--box <ssh alias>] [--apply]
#
# For spaces nobody uses any more (old test spaces) rather than moving them
# to Carloku. What it does, dry run until --apply:
#   1. `lchat remove --stop <host>` on the box: the route goes, the instance
#      and its bot/hooks sidecars stop, mesh peers are tombstoned. /data/<host>
#      and the parked S3 copy are KEPT — retirement is reversible by hand and
#      never deletes data (CLAUDE.md § Deploy: deploys are data-safe).
#   2. Its DNS A record: deleted through DNSimple when the zone is on the
#      Eleven account (11ch.at, elevenmessenger.com); otherwise named for the
#      zone's owner to delete (luan.chat and paulca.com are Paul's personal
#      account). A host only covered by a wildcard has nothing to delete.
#
# Opening the box SSH session owes a why-entry in the public access ledger;
# the verb drafts it (ops ledger) — review it before it ships.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
ELEVEN_ZONES="${CARLOKU_DNSIMPLE_ZONES:-11ch.at elevenmessenger.com}"

die() { echo "ops retire: $*" >&2; exit 1; }
say() { echo "ops retire: $*"; }

HOST="" BOX="elevenbox" APPLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --box) BOX="${2:-}"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    -h|--help) sed -n '4,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
    -*) die "unknown flag $1" ;;
    *) HOST="$1"; shift ;;
  esac
done
[ -n "$HOST" ] || die "usage: ops retire <host> [--box <ssh alias>] [--apply]"

zone=""
for z in $ELEVEN_ZONES; do case "$HOST" in *."$z") zone="$z" ;; esac; done

say "retire $HOST (box $BOX)${APPLY:+ — applying}"

# 1. The box.
row="$(ssh "$BOX" "/opt/lchat/lchat instances" 2>/dev/null | awk -v h="$HOST" '$1==h')"
[ -n "$row" ] || die "$BOX doesn't route $HOST (lchat instances) — wrong box, or already retired"
say "1/2 $row"
if [ -n "$APPLY" ]; then
  ssh "$BOX" "sudo -n /opt/lchat/lchat remove --stop $HOST"
else
  echo "  would run on $BOX: sudo -n /opt/lchat/lchat remove --stop $HOST   (DB/env + S3 copy kept)"
fi

# 2. DNS.
if [ -z "$zone" ]; then
  say "2/2 $HOST's zone isn't on the Eleven DNSimple account — its owner deletes any specific A record by hand (a wildcard-only host has none)"
else
  label="${HOST%."$zone"}"
  if [ -z "${DNSIMPLE_TOKEN:-}" ]; then
    json="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null || true)"
    if [ -z "$json" ] && [ -z "${BW_SESSION:-}" ]; then
      BW_SESSION="$(bw_unlock_session)" && export BW_SESSION || die "couldn't unlock Bitwarden (or export DNSIMPLE_TOKEN)"
      json="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null || true)"
    fi
    DNSIMPLE_TOKEN="$(printf '%s' "$json" | jq -r '.login.password // empty')"
    [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token (deploy/vault-items.sh)"
  fi
  rec="$(curl -fsS "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT/zones/$zone/records?name=$label&type=A" \
    -H "Authorization: Bearer $DNSIMPLE_TOKEN" | jq -r '.data[0].id // empty')"
  if [ -z "$rec" ]; then
    say "2/2 no specific A record for $HOST (wildcard only) — nothing to delete"
  elif [ -n "$APPLY" ]; then
    curl -fsS -X DELETE "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT/zones/$zone/records/$rec" \
      -H "Authorization: Bearer $DNSIMPLE_TOKEN" >/dev/null
    say "2/2 deleted $label.$zone A (record $rec)"
  else
    echo "  would delete: $label.$zone A (DNSimple record $rec)"
  fi
fi

say "this opened an operator SSH session — draft the ledger entry: ./deploy/ops ledger \"retired $HOST\""
