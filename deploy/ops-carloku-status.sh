#!/usr/bin/env bash
# 🤖 ops carloku status-site — the status site (status.elevenmessenger.com) as its
# own Carloku app, eleven-status (./status, docs/status.md § The status app).
#
#   ./deploy/ops carloku status-site plan                       read-only: where it stands
#   ./deploy/ops carloku status-site app       [--apply]        create the app (SHARED fleet) + ship landed main
#   ./deploy/ops carloku status-site instance  [--apply]        its one instance, plain config, the schedules
#   ./deploy/ops carloku status-site secrets   [--apply]        OWN TERMINAL: Amadan reader token + handles
#   ./deploy/ops carloku status-site import                     run the hourly job now (archive import, :22, Amadan)
#   ./deploy/ops carloku status-site archive-keys               rewrite status/archive-keys.txt from the old bucket
#   ./deploy/ops carloku status-site cutover   [--apply]        OWN TERMINAL: status.elevenmessenger.com → the app
#   ./deploy/ops carloku status-site rollback  [--apply]        OWN TERMINAL: the name back to CloudFront
#
# Why it is not `ops carloku service status` (and not `ops carloku status`,
# which shows an app's channels): every service there moves OFF
# a router box onto fleet `eleven`. This app must not live on fleet `eleven`
# at all — a status page has to stay up when kepler doesn't — so it is
# created UNPLACED, on Carloku's shared fleet, and it replaces an S3 +
# CloudFront site rather than a box unit (Paul's calls, 2026-11-28).
#
# SHAPE. App eleven-status, build probe /healthz ("ok <build>"), one instance
# at eleven-status.bdr.oncarlos.com on the default config bundle. Nothing
# runs on a timer inside the process; two `carlos schedule` entries POST to it
# with the instance's own CARLOS_ADMIN_TOKEN:
#   poll  every 5m  → /jobs/poll   the service checks
#   slow  every 1h  → /jobs/slow   :22 probe, Amadan, archive import, integrity
#
# DATA. Nothing is seeded. The first `slow` ticks copy the old site's every
# object (status/archive-keys.txt, ~280 MB, resumable) from the bucket's own
# public address, so the import still works after the flip. `import` runs
# that tick now instead of waiting for the hour.
#
# SECRETS (own terminal): the Bitwarden secure note "status.env" is the full
# copy of the app's sealed config, the vault contract's shape:
#   AMADAN_TOKEN          an Amadan agent token, role reader on the
#                         eleven account (agent "eleven-status"); Amadan
#                         grants per account, not per repo, and the app reads
#                         only eleven/messenger (the account is "eleven";
#                         amadan.net/elevenmessenger/messenger is an alias)
#   LCHAT_STATUS_HANDLES  author address=Public Name, comma-separated: how
#                         a ledger author shows (addresses are never shown)
# `secrets --apply` mints the token if the note lacks one, writes the note
# FIRST, then seals each key with `carlos secrets set KEY -` (value on stdin).
# No value is ever on argv, printed or written to disk.
#
# CUTOVER. status.elevenmessenger.com is a tofu-managed CNAME to CloudFront
# (infra/prod/status-domain.tf ignores its value, so this verb owns it).
# cutover attaches the name to the instance (TXT proof if asked), records the
# old target, repoints the CNAME at the platform's steering host and waits
# for the name to serve "ok <build>". rollback puts the CloudFront target
# back. The bucket and the distribution stay: they are the archive's source.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
APP=eleven-status
IHOST="${CARLOKU_STATUS_HOST:-eleven-status.bdr.oncarlos.com}"
NAME=status.elevenmessenger.com
ZONE=elevenmessenger.com
DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
BUCKET="${STATUS_BUCKET:-eleven-status-427880590669}"
AWS_PROFILE_STATUS="${STATUS_AWS_PROFILE:-eleven-dev}"
NOTE="status.env"
AMADAN_AGENT=eleven-status
AMADAN_REPO=eleven/messenger
AMADAN_NS="${AMADAN_REPO%%/*}"   # `amadan agent grant` takes the account, not the repo
FACTS="$HOME/secrets/carloku-status-cutover.facts"
# Plain config: the fleet boxes the :22 probe checks (label=address). Labels
# are what the page shows; addresses never leave this config.
BOXES="${STATUS_BOXES:-hypatia-whistling=89.167.122.227,kepler-conducting=77.68.125.53}"

CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }
C=(--account "$ACCOUNT" --app "$APP")

die() { echo "ops carloku status-site: $*" >&2; exit 1; }
say() { echo "ops carloku status-site: $*"; }
usage() { sed -n '5,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
APPLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -n "$verb" ] || usage

run() { if [ -n "$APPLY" ]; then "$@"; else printf '  would run:'; printf ' %q' "$@"; echo; fi; }

own_terminal_or_die() {
  [ -n "${CARLOKU_STATUS_TEST:-}" ] && return 0
  [ -z "${CLAUDECODE:-}" ] || die "$verb --apply is an own-terminal verb — refusing inside an agent shell (transcripts are public)"
  { [ -t 0 ] && [ -t 2 ]; } || die "$verb --apply needs a terminal (Bitwarden unlock)"
}

bw_ready() {
  local st
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked) BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"; export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  bw_run 60 sync >/dev/null 2>&1 || say "  (bw sync failed — continuing on the local cache)"
}
note_id() {  # the one item named exactly $1, or empty
  local ids n
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  [ "$n" -le 1 ] || die "$n Bitwarden items are named '$1' — trash the stale copy first"
  printf '%s' "$ids"
}
value_of() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }

app_exists() { carlos apps list --account "$ACCOUNT" 2>/dev/null | awk -v a="$APP" '$1==a {f=1} END {exit !f}'; }
instance_exists() { carlos instances list "${C[@]}" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$IHOST"; }
healthz() { curl -fsS --max-time 15 "https://$1/healthz" 2>/dev/null || true; }

# ---- DNS (Eleven's DNSimple account) -----------------------------------------
dnsimple_token() {
  [ -n "${DNSIMPLE_TOKEN:-}" ] && return 0
  bw_ready
  DNSIMPLE_TOKEN="$(bw_run 30 get item "lchat DNSimple DNS-01 token (11ch.at — Eleven Messenger acct 176940)" 2>/dev/null | jq -r '.login.password // empty')"
  [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token in Bitwarden (deploy/vault-items.sh BW_ITEM_DNSIMPLE)"
}
dns() {  # dns <method> <path> [json] — the token rides curl's config on stdin
  printf 'header = "Authorization: Bearer %s"\n' "$DNSIMPLE_TOKEN" \
    | curl -fsS -K - -X "$1" "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT$2" -H "Content-Type: application/json" ${3:+-d "$3"}
}
record() {  # record <type> <label> → "<id> <content>" or empty
  dns GET "/zones/$ZONE/records?name=$2&type=$1&per_page=100" | jq -r --arg n "$2" '[.data[] | select(.name == $n)][0] | select(.) | "\(.id) \(.content)"'
}

case "$verb" in
plan)
  if app_exists; then
    say "app $APP: $(carlos apps list --account "$ACCOUNT" | awk -v a="$APP" '$1==a {$1=""; print}')"
    instance_exists && say "instance $IHOST: $(healthz "$IHOST" | head -c 60)" || say "instance $IHOST: not yet (instance --apply)"
    printf '  plain:  '; carlos env list "${C[@]}" 2>/dev/null | awk 'NR>1 {printf "%s ", $1}'; echo
    printf '  sealed: '; carlos secrets list "${C[@]}" 2>/dev/null | awk 'NR>1 {printf "%s ", $1}'; echo
    carlos schedule ls "${C[@]}" 2>/dev/null | sed 's/^/  /' || true
    carlos domains list "${C[@]}" 2>/dev/null | sed 's/^/  /' || true
  else
    say "app $APP: not created yet (app --apply)"
  fi
  say "DNS $NAME → $(dig +short CNAME "$NAME" @1.1.1.1 2>/dev/null | paste -sd, - || true)"
  say "old site: $(curl -fsS -o /dev/null -w '%{http_code}' --max-time 10 "https://$NAME/fleet.json" 2>/dev/null || echo unreachable) from https://$NAME/fleet.json"
  ;;

app)
  if app_exists; then
    loc="$(carlos apps list --account "$ACCOUNT" | awk -v a="$APP" '$1==a {$1=""; $2=""; print}')"
    case "$loc" in *fleet*) die "$APP is placed on a customer fleet ($loc) — the status app must be on the shared fleet; pick another name" ;; esac
    say "$APP exists ($loc)"
  else
    say "create $APP on the SHARED fleet (no --place), build probe /healthz"
    run carlos apps create "${C[@]}" --build-probe /healthz
  fi
  say "enable instances for $APP (channel edge)"
  run carlos instances enable "${C[@]}" --channel edge
  say "ship landed main to $APP"
  run "$here/ops-carloku.sh" deploy "$APP"
  ;;

instance)
  app_exists || die "$APP doesn't exist yet — app --apply first"
  if instance_exists; then say "instance $IHOST exists"
  else
    say "create $IHOST (channel edge, default bundle)"
    run carlos instances create "${C[@]}" --no-prompt --host "$IHOST" --channel edge
  fi
  say "plain config: LCHAT_STATUS_BOXES (labels + addresses of the fleet boxes)"
  run carlos env set "${C[@]}" --no-prompt "LCHAT_STATUS_BOXES=$BOXES"
  say "schedules: poll every 5m → /jobs/poll, slow every 1h → /jobs/slow"
  run carlos schedule set "${C[@]}" --name poll --every 5m --path /jobs/poll
  run carlos schedule set "${C[@]}" --name slow --every 1h --path /jobs/slow
  [ -z "$APPLY" ] && { echo "  (dry run — add --apply)"; exit 0; }
  say "wait for https://$IHOST/healthz"
  deadline=$(( $(date +%s) + 900 ))
  until case "$(healthz "$IHOST")" in "ok "?*) true ;; *) false ;; esac; do
    [ "$(date +%s)" -lt "$deadline" ] || die "$IHOST isn't answering after 15m — carlos logs ${C[*]} --host $IHOST"
    printf '.'; sleep 15
  done; echo
  say "$IHOST answers: $(healthz "$IHOST"). Run 'import' to start the archive copy now."
  ;;

secrets)
  app_exists || die "$APP doesn't exist yet — app --apply first"
  if [ -z "$APPLY" ]; then
    say "would: read note '$NOTE' (create it if missing); if it has no AMADAN_TOKEN, create Amadan agent"
    say "  '$AMADAN_AGENT', grant it reader on the $AMADAN_NS account, mint its token; write the note first;"
    say "  then seal AMADAN_TOKEN and LCHAT_STATUS_HANDLES on $APP (values on stdin, never shown)"
    echo "  (dry run — add --apply, in your own terminal)"; exit 0
  fi
  own_terminal_or_die
  command -v amadan >/dev/null || die "the amadan CLI is required"
  bw_ready
  id="$(note_id "$NOTE")"
  text=""; [ -z "$id" ] || text="$(bw_run 30 get item "$id" 2>/dev/null | jq -r '.notes // ""')"
  tok="$(value_of "$text" AMADAN_TOKEN)"
  if [ -z "$tok" ]; then
    say "minting an Amadan reader token (agent $AMADAN_AGENT, reader on the $AMADAN_NS account)"
    amadan agent list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$AMADAN_AGENT" || amadan agent create "$AMADAN_AGENT" >/dev/null
    amadan agent grant "$AMADAN_AGENT" "$AMADAN_NS" -role reader >/dev/null
    tok="$(amadan agent token create "$AMADAN_AGENT" | sed -n 's/^New agent token: //p')"
    [ -n "$tok" ] || die "amadan did not print a token"
    text="$(printf '%s\n' "$text" | grep -v '^AMADAN_TOKEN=' || true)"
    text="$(printf 'AMADAN_TOKEN=%s\n%s' "$tok" "$text")"
  fi
  if [ -z "$(value_of "$text" LCHAT_STATUS_HANDLES)" ]; then
    printf 'Ledger authors as address=Public Name pairs, comma-separated (Enter to skip): ' >&2
    IFS= read -r handles </dev/tty || handles=""
    [ -z "$handles" ] || text="$(printf '%s\nLCHAT_STATUS_HANDLES=%s' "$text" "$handles")"
  fi
  # The vault first: a sealed value that exists nowhere else is a lost value.
  if [ -z "$id" ]; then
    bw_run 30 get template item | OPS_NOTES="$text" jq --arg n "$NOTE" '.type = 2 | .name = $n | .notes = env.OPS_NOTES | .secureNote = {type: 0} | .login = null' \
      | bw encode | bw_run_stdin 60 create item >/dev/null
  else
    bw_run 30 get item "$id" | OPS_NOTES="$text" jq '.notes = env.OPS_NOTES' | bw encode | bw_run_stdin 60 edit item "$id" >/dev/null
  fi
  say "note '$NOTE' written"
  for k in AMADAN_TOKEN LCHAT_STATUS_HANDLES; do
    v="$(value_of "$text" "$k")"
    [ -n "$v" ] || continue
    printf '%s' "$v" | carlos secrets set "${C[@]}" "$k" - >/dev/null
    say "sealed $k"
  done
  unset tok text v handles
  say "the app reads them on its next start: carlos restart ${C[*]}"
  ;;

import)
  say "run the hourly job now (archive import, :22 probe, Amadan) — progress: carlos logs ${C[*]}"
  carlos schedule run "${C[@]}" --name slow
  ;;

archive-keys)
  # Needs read access to the bucket (the AWS dev profile); the instance itself
  # can't list it, so this list is how it knows what to copy.
  out="$root/status/archive-keys.txt"
  aws --profile "$AWS_PROFILE_STATUS" s3 ls --recursive "s3://$BUCKET/" | awk '{print $4}' | LC_ALL=C sort > "$out.tmp"
  [ -s "$out.tmp" ] || { rm -f "$out.tmp"; die "the bucket listing came back empty"; }
  mv "$out.tmp" "$out"
  say "$(wc -l < "$out" | tr -d ' ') keys → status/archive-keys.txt (commit it in a PR)"
  ;;

cutover)
  [ -z "$APPLY" ] || own_terminal_or_die
  instance_exists || die "$IHOST doesn't exist yet — instance --apply first"
  case "$(healthz "$IHOST")" in "ok "?*) ;; *) die "$IHOST isn't answering /healthz — nothing changed" ;; esac
  say "cutover: $NAME (now CNAME $(dig +short CNAME "$NAME" @1.1.1.1 | head -1)) → $APP ($IHOST)"
  if [ -z "$APPLY" ]; then
    echo "  would attach $NAME to $IHOST (TXT proof if asked), record the old CNAME in $FACTS,"
    echo "  point the CNAME at the platform's steering host (TTL 60), wait for https://$NAME/healthz"
    echo "  (dry run — add --apply, in your own terminal)"; exit 0
  fi
  dnsimple_token
  umask 077; mkdir -p "$(dirname "$FACTS")"
  old="$(record CNAME status)"; [ -n "$old" ] || die "no CNAME record 'status' in $ZONE"
  { echo "old_cname ${old#* }"; echo "record_id ${old%% *}"; echo "started $(date -u +%FT%TZ)"; } > "$FACTS"
  out="$(carlos domains attach "${C[@]}" --route "$IHOST" "$NAME" 2>&1)" || { printf '%s\n' "$out" >&2; die "domains attach failed — DNS untouched"; }
  printf '%s\n' "$out" | sed 's/^/  /'
  proof="$(printf '%s\n' "$out" | sed -n 's/^Add:  TXT \([^ ]*\) -> \(.*\)$/\1 \2/p' | head -1)"
  if [ -n "$proof" ]; then
    pname="${proof%% *}"; pname="${pname%.}"; pname="${pname%."$ZONE"}"
    dns POST "/zones/$ZONE/records" "$(jq -nc --arg n "$pname" --arg c "${proof#* }" '{type:"TXT",name:$n,content:$c,ttl:60}')" >/dev/null
    sleep 30
    carlos domains verify "${C[@]}" "$NAME" || die "proof not accepted yet — rerun cutover --apply in a minute (DNS for $NAME untouched)"
    out="$(carlos domains list "${C[@]}" 2>&1)"
  fi
  target="$(printf '%s\n' "$out" | sed -nE 's/^ *(or:|Create:) CNAME [^ ]+ -> ([^ ]+) .*/\2/p' | head -1)"
  [ -n "$target" ] || die "the platform offered no CNAME for $NAME (it may want A records) — DNS untouched; see: carlos domains list ${C[*]}"
  target="${target%.}"
  echo "new_cname $target" >> "$FACTS"
  say "point $NAME CNAME → $target (TTL 60)"
  dns PATCH "/zones/$ZONE/records/${old%% *}" "$(jq -nc --arg c "$target" '{content:$c,ttl:60}')" >/dev/null
  say "wait for https://$NAME/healthz to come from $APP (the certificate is minted on first request)"
  deadline=$(( $(date +%s) + 900 ))
  until case "$(healthz "$NAME")" in "ok "?*) true ;; *) false ;; esac; do
    [ "$(date +%s)" -lt "$deadline" ] || die "$NAME isn't serving $APP after 15m — undo: ops carloku status-site rollback --apply"
    printf '.'; sleep 20
  done; echo
  echo "done $(date -u +%FT%TZ)" >> "$FACTS"
  say "$NAME is served by $APP. Undo: ops carloku status-site rollback --apply"
  ;;

rollback)
  [ -s "$FACTS" ] || die "no recorded cutover ($FACTS)"
  [ -z "$APPLY" ] || own_terminal_or_die
  old="$(sed -n 's/^old_cname //p' "$FACTS")"; rid="$(sed -n 's/^record_id //p' "$FACTS")"
  say "point $NAME CNAME back → $old"
  [ -z "$APPLY" ] && { echo "  (dry run — add --apply, in your own terminal)"; exit 0; }
  dnsimple_token
  dns PATCH "/zones/$ZONE/records/$rid" "$(jq -nc --arg c "$old" '{content:$c,ttl:300}')" >/dev/null
  say "done; the app keeps running at https://$IHOST"
  ;;

*) usage ;;
esac
