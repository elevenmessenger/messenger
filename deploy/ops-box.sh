#!/usr/bin/env bash
# 🤖 ops box — wind a router box down for good, once nothing it serves is
# live (Phase 2 + the DNS listing of Phase 3 of retiring elevenbox; the plan
# lives with the operators). The box is snapshotted and powered off by hand
# afterwards, then rebuilt clean as a Carloku fleet box.
#
#   ./deploy/ops box retire <box> --since <UTC time> [--apply]
#   ./deploy/ops box retire <box> --ledger-check        read-only, no SSH: did the status app import the last sessions?
#   ./deploy/ops box retire <box> --dns [--ip <ipv4>]   read-only, no SSH: every DNS record still naming the box
#
# What `retire` does, in order, each step skipped when already done (so a
# re-run finishes a stopped one and changes nothing on a finished one):
#   1. One last pass of the SSH-access collector (lchat-ssh-ledger.service),
#      so every closed operator session is published to the old status
#      bucket, where the status app imports it (status/archive.go). The
#      collector publishes a session only after 20 quiet minutes, so THIS
#      session is never in it: it is covered by its own why-entry (ops
#      ledger), as kepler's sessions are. A re-run 20+ minutes later
#      publishes the previous one.
#   2. Stop and disable the box's timers: the old static status site
#      (lchat-status), the collector (lchat-ssh-ledger), the hardening report
#      (lchat-hardening) and the control binary's self-update (lchat-update).
#   3. Stop and disable lchat-litestream: on stop it closes each database,
#      shipping what it holds. Then every replica under s3://<bucket>/fleet/
#      is listed: its newest object must be at or after --since (when the
#      last service on the box stopped taking writes). A database written
#      after its newest object is a FAIL and the verb stops before step 4.
#      An older newest object is fine only for a database that wasn't
#      written since, which the box's own file times prove when readable.
#   4. Stop and disable lchat-router: the box stops answering 80/443.
# Then it lists any lchat unit still running and prints the operator's
# manual next steps (Hetzner snapshot, then power off) and the ledger draft.
#
# Every box command goes through the committed sudoers allowlist
# (deploy/sudoers-operators): `sudo -n /usr/local/sbin/lchat-svc <verb>
# <unit>`, or unprivileged reads (systemctl list-units, /etc/litestream.yml,
# stat). Nothing here needs a new allowlist line.
#
# Dry run until --apply (the dry run still opens a read-only SSH session to
# show the box's unit states — that owes a ledger why-entry too).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

BACKUP_BUCKET="${LCHAT_FLEET_BACKUP_BUCKET:-eleven-prod-fleet-backup-427880590669}"
BACKUP_REGION="${LCHAT_FLEET_BACKUP_REGION:-eu-west-1}"
AWS_PROFILE_NAME="${LCHAT_BOX_AWS_PROFILE:-eleven-dev}"
STATUS_BUCKET_URL="${LCHAT_STATUS_ARCHIVE_URL:-https://eleven-status-427880590669.s3.eu-west-1.amazonaws.com}"
STATUS_APP_URL="${LCHAT_STATUS_URL:-https://status.elevenmessenger.com}"
DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
ELEVEN_ZONES="${LCHAT_BOX_DNS_ZONES:-11ch.at elevenmessenger.com 11relay.com}"
PERSONAL_DNS_CONTEXT="${CARLOKU_PERSONAL_DNS_CONTEXT:-production}"
TIMERS="lchat-status.timer lchat-ssh-ledger.timer lchat-hardening.timer lchat-update.timer"
SVC="sudo -n /usr/local/sbin/lchat-svc"
# Seconds to let a just-stopped replicator's last uploads land before listing.
SETTLE="${LCHAT_BOX_SETTLE_SECONDS:-20}"
# Seconds a database file may be newer than its newest replica object (see
# replicas_check).
SLACK="${LCHAT_BOX_REPLICA_SLACK_SECONDS:-120}"

die() { echo "ops box: $*" >&2; exit 1; }
say() { echo "ops box: $*"; }
usage() { sed -n '7,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
[ "$verb" = retire ] || usage
BOX="" APPLY="" SINCE="" MODE="retire" IP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --since) SINCE="${2:-}"; shift 2 ;;
    --dns) MODE=dns; shift ;;
    --ledger-check) MODE=ledger; shift ;;
    --ip) IP="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$BOX" ] || die "one box at a time"; BOX="$1"; shift ;;
  esac
done
[ -n "$BOX" ] || usage
# The public address DNS would name (the ssh alias reaches the box over the
# operators' tunnel, so it can't be read from ~/.ssh/config).
if [ -z "$IP" ]; then
  case "$BOX" in
    elevenbox) IP=89.167.122.227 ;;
  esac
fi

on_box() { ssh -o ConnectTimeout=15 "$BOX" "$@"; }
aws_() {
  if [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then aws --region "$BACKUP_REGION" "$@"
  else aws --profile "$AWS_PROFILE_NAME" --region "$BACKUP_REGION" "$@"; fi
}
epoch() {  # ISO-8601 UTC → epoch seconds (BSD or GNU date)
  local t="${1%Z}"; t="${t%+00:00}"; t="${t%.*}"
  date -u -j -f '%Y-%m-%dT%H:%M:%S' "$t" +%s 2>/dev/null || date -u -d "$t" +%s 2>/dev/null
}

# ---- --ledger-check: the last sessions, in the bucket and in the app --------
ledger_check() {
  local a b missing
  a="$(curl -fsS --max-time 30 "$STATUS_BUCKET_URL/ssh-sessions.json" 2>/dev/null || true)"
  b="$(curl -fsS --max-time 30 "$STATUS_APP_URL/ssh-sessions.json" 2>/dev/null || true)"
  [ -n "$a" ] || { say "couldn't read $STATUS_BUCKET_URL/ssh-sessions.json"; return 1; }
  [ -n "$b" ] || { say "couldn't read $STATUS_APP_URL/ssh-sessions.json"; return 1; }
  say "published by $BOX: $(printf '%s' "$a" | jq -r '"\(.sessions | length) sessions, the last ending \([.sessions[].end] | max)"')"
  say "held by the status app: $(printf '%s' "$b" | jq -r '"\(.sessions | length) sessions, the last ending \([.sessions[].end] | max)"')"
  # Imported = every session the box published is in the app's copy (the
  # file's own "generated" stamp moves on every collect, so bytes can differ).
  missing="$(jq -rn --argjson a "$a" --argjson b "$b" '($b.sessions | map(.id)) as $have | [$a.sessions[].id | select(. as $i | $have | index($i) | not)] | length')"
  if [ "$missing" = 0 ]; then
    say "imported: $STATUS_APP_URL/access shows every session $BOX published"
    return 0
  fi
  say "NOT imported yet ($missing session(s) missing): the status app re-reads the bucket's ssh-sessions.json at most every 6h (status/main.go slowJob) — re-run --ledger-check later"
  return 1
}

# ---- --dns: what still names the box ----------------------------------------
dnsimple_token() {
  [ -n "${DNSIMPLE_TOKEN:-}" ] && return 0
  if [ -z "${BW_SESSION:-}" ]; then
    BW_SESSION="$(bw_unlock_session)" && export BW_SESSION || die "couldn't unlock Bitwarden (or export DNSIMPLE_TOKEN)"
  fi
  DNSIMPLE_TOKEN="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null | jq -r '.login.password // empty')"
  [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token in '$BW_ITEM_DNSIMPLE' (deploy/vault-items.sh)"
}
dns_get() {  # the token rides curl's config on stdin, never argv
  printf 'header = "Authorization: Bearer %s"\n' "$DNSIMPLE_TOKEN" \
    | curl -fsS -K - "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT$1"
}
dns_listing() {
  [ -n "$IP" ] || die "--dns needs the box's public address: --ip <ipv4>"
  dnsimple_token
  say "records naming $IP (or a name that does) in the Eleven DNSimple account ($DNSIMPLE_ACCOUNT):"
  local z page pages rows names n=0
  for z in $ELEVEN_ZONES; do
    page=1; pages=1; rows=""
    while [ "$page" -le "$pages" ]; do
      out="$(dns_get "/zones/$z/records?per_page=100&page=$page")"
      pages="$(printf '%s' "$out" | jq -r '.pagination.total_pages // 1')"
      rows="$rows$(printf '%s' "$out" | jq -r '.data[] | "\(.id)\t\(.type)\t\(.name)\t\(.content)"')"$'\n'
      page=$((page + 1))
    done
    # Direct hits, then CNAMEs onto a name that is one.
    names="$(printf '%s' "$rows" | awk -F'\t' -v ip="$IP" -v z="$z" '$4==ip {print ($3==""?z:$3"."z)}')"
    printf '%s' "$rows" | awk -F'\t' -v ip="$IP" -v z="$z" -v names="$names" '
      BEGIN { split(names, a, "\n"); for (i in a) hit[a[i]] = 1 }
      $4 == ip || ($2 == "CNAME" && hit[$4]) {
        printf "  %-10s %-5s %-44s %s\n", $1, $2, ($3 == "" ? z : $3 "." z), $4 }'
    n=$((n + $(printf '%s' "$rows" | awk -F'\t' -v ip="$IP" '$4==ip' | grep -c . || true)))
  done
  [ "$n" -gt 0 ] || say "  none"
  say "delete them in DNSimple once nothing behind them is wanted (the zone's own records page; the ids are above)"
  if command -v dnsimple >/dev/null 2>&1 && dnsimple --context "$PERSONAL_DNS_CONTEXT" zones list --all >/dev/null 2>&1; then
    say "Paul's personal DNSimple account (context '$PERSONAL_DNS_CONTEXT') — records naming $IP, for him to delete:"
    for z in $(dnsimple --context "$PERSONAL_DNS_CONTEXT" zones list --all --format '{{range .}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null); do
      dnsimple --context "$PERSONAL_DNS_CONTEXT" records list "$z" --all --format '{{range .}}{{.ID}} {{.Type}} {{.Name}} {{.Content}}{{"\n"}}{{end}}' 2>/dev/null \
        | awk -v ip="$IP" -v z="$z" '$4==ip {printf "  %-10s %-5s %s\n", $1, $2, ($3==""?z:$3"."z)}'
    done
  else
    say "Paul's personal DNSimple account isn't reachable from here (dnsimple CLI context '$PERSONAL_DNS_CONTEXT'): Paul checks his own zones for records at $IP"
  fi
}

# ---- retire -------------------------------------------------------------------
# unit_state <unit> → "<active> <enabled>" as the box sees it.
unit_state() {
  local a e
  a="$(on_box "$SVC is-active $1" 2>/dev/null || true)"; a="${a%%$'\n'*}"
  e="$(on_box "$SVC is-enabled $1" 2>/dev/null || true)"; e="${e%%$'\n'*}"
  echo "${a:-unknown} ${e:-not-found}"
}
# stand_down <unit>: stop + disable, unless it already is (or doesn't exist).
stand_down() {
  local st; st="$(unit_state "$1")"
  case "$st" in
    *" not-found"|*" ") say "  $1: not on $BOX — nothing to stop"; return 0 ;;
    "inactive disabled"|"failed disabled"|"inactive static"|"inactive masked") say "  $1: already stopped ($st)"; return 0 ;;
  esac
  if [ -n "$APPLY" ]; then
    on_box "$SVC disable --now $1" >/dev/null
    say "  $1: stopped and disabled (was $st)"
  else
    echo "  would run on $BOX: $SVC disable --now $1   (now: $st)"
  fi
}

# replicas_check <since epoch>: newest object per fleet/<db>/ vs --since and
# the box's own file times. FAIL on a database written after its newest copy.
replicas_check() {
  local since="$1" dbs db newest ne local_t fails=0
  dbs="$(on_box "cat /etc/litestream.yml" 2>/dev/null | sed -n 's/^ *path: fleet\/\(.*\)$/\1/p')"
  [ -n "$dbs" ] || dbs="$(aws_ s3api list-objects-v2 --bucket "$BACKUP_BUCKET" --prefix fleet/ --delimiter / --query 'CommonPrefixes[].Prefix' --output text 2>/dev/null | tr '\t' '\n' | sed -n 's#^fleet/\(.*\)/$#\1#p')"
  [ -n "$dbs" ] || { say "  no replicated databases found (/etc/litestream.yml, s3://$BACKUP_BUCKET/fleet/)"; return 1; }
  # Last write per file on the box (db or its WAL), when the operator can stat them.
  local times; times="$(on_box "cd /data 2>/dev/null && stat -c '%n %Y' *.db *.db-wal 2>/dev/null" 2>/dev/null || true)"
  for db in $dbs; do
    newest="$(aws_ s3api list-objects-v2 --bucket "$BACKUP_BUCKET" --prefix "fleet/$db/" --query 'sort_by(Contents,&LastModified)[-1].LastModified' --output text 2>/dev/null || true)"
    if [ -z "$newest" ] || [ "$newest" = None ]; then printf '  FAIL %-28s no objects under fleet/%s/\n' "$db" "$db"; fails=$((fails + 1)); continue; fi
    ne="$(epoch "$newest")"
    local_t="$(printf '%s\n' "$times" | awk -v a="$db" -v b="$db-wal" '$1==a || $1==b {if ($2 > m) m = $2} END {print m+0}')"
    # A file written after its newest copy (plus SLACK: litestream itself
    # checkpoints the WAL into the database file just after it uploads,
    # which moves the file times without anything new to ship) was not all
    # shipped — whatever --since says.
    if [ "$local_t" -gt $((ne + SLACK)) ]; then
      printf '  FAIL %-28s newest %s but written on %s at %s — not all of it reached S3\n' "$db" "$newest" "$BOX" "$(date -u -r "$local_t" +%FT%TZ 2>/dev/null || echo "$local_t")"; fails=$((fails + 1))
    elif [ "${ne:-0}" -ge "$since" ]; then
      printf '  ok   %-28s newest %s (at or after --since)\n' "$db" "$newest"
    elif [ "$local_t" -gt 0 ]; then
      printf '  ok   %-28s newest %s; not written on %s since (last write %s)\n' "$db" "$newest" "$BOX" "$(date -u -r "$local_t" +%FT%TZ 2>/dev/null || echo "$local_t")"
    else
      printf '  FAIL %-28s newest %s is before --since, and %s'"'"'s file times are unreadable here, so idle can'"'"'t be told from lost\n' "$db" "$newest" "$BOX"; fails=$((fails + 1))
    fi
  done
  [ "$fails" = 0 ]
}

retire() {
  if [ -n "$APPLY" ]; then
    [ -n "$SINCE" ] || die "--since <UTC time> is required with --apply: when the box's last service stopped taking writes (e.g. 2026-12-01T21:42:00Z)"
  fi
  local since=0
  if [ -n "$SINCE" ]; then since="$(epoch "$SINCE")"; [ -n "$since" ] || die "--since '$SINCE' isn't a UTC time like 2026-12-01T21:42:00Z"; fi
  say "retire $BOX${APPLY:+ — applying}"
  on_box true || die "can't reach $BOX over SSH — nothing changed"

  # 1. The collector's last pass, before its timer goes.
  st="$(unit_state lchat-ssh-ledger.service)"
  case "$st" in
    *" not-found") say "1 lchat-ssh-ledger.service: not on $BOX — no collector to run" ;;
    *)
      if [ -n "$APPLY" ]; then
        say "1 one last SSH-ledger collect (lchat-ssh-ledger.service)"
        on_box "$SVC start lchat-ssh-ledger.service" >/dev/null || die "the collector's last pass failed — journalctl -u lchat-ssh-ledger on $BOX; nothing else changed"
      else
        echo "  would run on $BOX: $SVC start lchat-ssh-ledger.service   (one collect pass; this session is covered by its why-entry)"
      fi ;;
  esac

  # 2. The timers.
  say "2 stop and disable the box's timers"
  for t in $TIMERS; do stand_down "$t"; done

  # 3. Litestream: stop (it ships what it holds as it closes), then prove it.
  say "3 lchat-litestream: stop, then check every replica under s3://$BACKUP_BUCKET/fleet/"
  stand_down lchat-litestream.service
  if [ -n "$APPLY" ]; then
    sleep "$SETTLE"
    replicas_check "$since" || die "a replica is behind its database (above) — lchat-router left running; investigate, then re-run (litestream: ssh $BOX $SVC start lchat-litestream)"
  elif [ -n "$SINCE" ]; then
    say "  as things stand (the replicator is still running):"
    replicas_check "$since" || true
  else
    echo "  would list every replica's newest object against --since (required with --apply)"
  fi

  # 4. The router last: the box stops answering 80/443.
  say "4 lchat-router"
  stand_down lchat-router.service

  say "lchat units still running on $BOX:"
  on_box "systemctl list-units --type=service,timer --state=active --no-legend --plain 'lchat*'" 2>/dev/null | awk '{print "  " $1}' || true
  [ -n "$APPLY" ] || { echo "  (dry run — add --apply)"; }
  cat <<EOF
ops box: next, by hand:
  - the status app's copy of the last sessions: ./deploy/ops box retire $BOX --ledger-check
    (re-run it until it says imported; ${STATUS_APP_URL#https://}/access)
  - this session's why-entry: ./deploy/ops ledger "retired $BOX: final ledger pass, timers, replicator and router stopped"
  - Hetzner console (or API): take a snapshot of $BOX — the whole disk, /data and its env files — and wait for it to finish; THEN power it off
  - DNS still naming it: ./deploy/ops box retire $BOX --dns   (in your own terminal: the DNSimple token)
EOF
}

case "$MODE" in
  ledger) ledger_check ;;
  dns) dns_listing ;;
  retire) retire ;;
esac
