#!/usr/bin/env bash
# 🤖 ops carloku service — move one of Eleven's sibling services off a router
# box (elevenbox) onto its own Carloku app on fleet `eleven`.
#
#   ./deploy/ops carloku service plan     <svc>                       read-only
#   ./deploy/ops carloku service app      <svc> [--apply]             create the app (placed) + ship landed main
#   ./deploy/ops carloku service env      <svc> [--apply]             OWN TERMINAL: the Bitwarden note → its bundle
#   ./deploy/ops carloku service cutover  <svc> --to <ip> [--host-suffix -2] [--apply]   OWN TERMINAL
#   ./deploy/ops carloku service rollback <svc> [--apply]             OWN TERMINAL
#   ./deploy/ops carloku service retire   <svc>                       read-only: is the old copy fully off?
#
#   svc ∈ links | fetch | push | connect | home | tunnel   (cloud waits for
#   its provisioning redesign)
#
# Paul's calls (2026-11-24): one Carloku app per service; accept the 3–12
# minute certificate wait inside each window; a throwaway seed of home's
# database before the real home cutover (--host-suffix gives a burnable
# instance host). Design + trust notes: docs/carlos-deploy.md.
#
# SHAPE. Each service is an app `eleven-<svc>` placed on fleet/eleven, built
# from landed main (`ops carloku deploy` knows each app's Go package), with
# one instance at the platform name `eleven-<svc>.<account domain>` bound to
# an environment bundle named after the service. The PUBLIC name is attached
# on top (`carlos domains attach`) and its A record pointed straight at the
# fleet box — the pattern every space move used. Instance hosts can never be
# reused, the public name can: a bad seed burns `eleven-home`, a retry uses
# `--host-suffix -2`, and home.elevenmessenger.com (the passkeys' RP ID)
# never changes. A domain claim is not under the never-reuse rule: a
# re-attach in the same app just repoints its route.
#
# DATA. links has none. fetch, push, connect, home and tunnel start from a
# copy of their elevenbox database (`lchat service snapshot`, VACUUM INTO, streamed
# over SSH into a 0600 file) via `carlos instances create --seed-file`, which
# needs fleet `eleven` to have exactly one active box (kepler).
#   overlap (links, fetch, push, connect, tunnel): snapshot while running,
#     serve from both while DNS drains, then stop the old unit. Their writes
#     between the snapshot and the flip are disposable (last_used_at, cache
#     rows; for the tunnel, a relay hostname first claimed in that window).
#   freeze (home): stop the old unit FIRST, then snapshot — accounts, passkeys
#     and backups written in the window must not be split across copies.
#
# SECRETS. `env` reads the `<svc>.env` secure note (vault contract,
# deploy/vault-items.sh) — the note is the full copy of /data/<svc>.env,
# which operators can't read — and writes the bundle: known-public keys with
# `carlos env set`, everything else sealed ONE KEY AT A TIME with
# `carlos secrets set KEY -`, the value on stdin. No value is ever on argv,
# printed, or written to disk; only key names are shown. Keys the platform
# supplies are dropped; AWS_* (which Carloku strips) are renamed to the
# service's own names; a PEM is stored base64 (push reads either). A value
# Carloku refuses (quotes, backslashes, newlines — e.g. JSON) stops the verb
# naming the KEY, never the value.
#
# TUNNEL. The `lchat try` / relay gateway (lchat tunnel serve, internal/tunnel)
# answers every try-*/r-* name itself, so its relay domain is attached with
# --wildcard --catchall: one claim and one certificate cover every name, all
# of them reaching the one instance, and the gateway runs with
# LCHAT_TUNNEL_ROUTES=catchall (it publishes nothing per tunnel). The
# wildcard certificate is issued by DNS-01 through a delegation CNAME
# (_acme-challenge.<domain> → the platform's zone) that the cutover creates
# when the attach asks for it — and which ends the router box's own DNS-01
# renewals for that domain, so rollback deletes it again. The app's edge
# protection is set to record-only before any name points at it: a bot
# challenge page answering a tunnelled WebSocket would break `lchat try`
# outright, and the gateway's own per-IP limits are the trial policy. Its
# state is the relay claims (/data/tunnel-claims.db): relays reconnect within
# ~32s of the old unit stopping and keep their hostnames; live trials end at
# that point by design (`lchat try` prints a fresh address on its next run).
# Its env is configuration only (no secret, no Bitwarden note) and lives in
# this table.
#
# Every write is a dry run until --apply. Opening box SSH sessions owes a
# why-entry in the public access ledger (ops ledger).
set -euo pipefail
# No pathname expansion: name lists are word-split on purpose and one of
# them is "*.<domain>".
set -f

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
PLACE="${CARLOKU_SERVICE_PLACE:-fleet/eleven}"
# The account's platform domain: instance hosts are <label>.<this>.
INSTANCE_DOMAIN="${CARLOKU_SERVICE_DOMAIN:-bdr.oncarlos.com}"
BOX="${CARLOKU_SERVICE_BOX:-elevenbox}"
DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
DNSIMPLE_ZONES="${CARLOKU_DNSIMPLE_ZONES:-11ch.at elevenmessenger.com 11relay.com}"
# Seconds to let resolvers drain off the old address before an overlap-style
# cutover stops the old unit (TTLs are 60s; allow stragglers).
DRAIN_SECONDS="${CARLOKU_SERVICE_DRAIN_SECONDS:-300}"
SECRETS_DIR="$HOME/secrets"

CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }

die() { echo "ops carloku service: $*" >&2; exit 1; }
say() { echo "ops carloku service: $*"; }
usage() { sed -n '5,13p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
SVC="" APPLY="" TO="" SUFFIX=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --to) TO="${2:-}"; shift 2 ;;
    --host-suffix) SUFFIX="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$SVC" ] || die "one service at a time"; SVC="$1"; shift ;;
  esac
done
[ -n "$verb" ] && [ -n "$SVC" ] || usage

# ---- the table: everything that differs per service lives here -------------
#   APP     the Carloku app            PKG    Go package it ships
#   MODE    LCHAT_SERVICE (lchat modes only)
#   NAMES   public names attached on top of the instance
#   UNIT    the elevenbox unit         NOTE   the Bitwarden secure note
#   SEED    yes = seeded from the box's DB    STYLE  overlap | freeze
#   DBFILE  that DB's name in the box's /data (default <svc>.db)
#   WILD    names attached --wildcard --catchall (their *.<name> moves too)
#   CONF    plain bundle values that aren't in a note (configuration only)
#   RECORD_ONLY  yes = the app's edge protection only records, never challenges
DBFILE="$SVC.db" WILD="" CONF="" RECORD_ONLY=""
case "$SVC" in
  links)   APP=eleven-links;   PKG=.;        MODE=links; NAMES="11ch.at";                     UNIT=lchat-links;   NOTE="";               SEED="";    STYLE=overlap ;;
  fetch)   APP=eleven-fetch;   PKG=.;        MODE=fetch; NAMES="fetch.11ch.at";               UNIT=lchat-fetch;   NOTE="$BW_ITEM_FETCH_ENV"; SEED=yes;   STYLE=overlap ;;
  push)    APP=eleven-push;    PKG=./push;   MODE="";    NAMES="push.elevenmessenger.com";    UNIT=lchat-push;    NOTE="$BW_ITEM_PUSH_ENV"; SEED=yes; STYLE=overlap ;;
  connect) APP=eleven-connect; PKG=./broker; MODE="";    NAMES="connect.elevenmessenger.com"; UNIT=lchat-connect; NOTE="$BW_ITEM_CONNECT_ENV"; SEED=yes;   STYLE=overlap ;;
  home)    APP=eleven-home;    PKG=./home;   MODE="";    NAMES="home.elevenmessenger.com";    UNIT=lchat-home;    NOTE="$BW_ITEM_HOME_ENV"; SEED=yes; STYLE=freeze ;;
  # The relay domain goes first, so a tunnel minted on the new gateway is
  # reachable before clients are sent there; elevenbox's --max-relays 20
  # beta cap (a unit drop-in there) rides along as env.
  tunnel)  APP=eleven-tunnel;  PKG=.;        MODE=tunnel; NAMES="11relay.com tunnel.11ch.at"; UNIT=lchat-tunnel; NOTE="";             SEED=yes;   STYLE=overlap
           DBFILE=tunnel-claims.db; WILD="11relay.com"; RECORD_ONLY=yes
           CONF="LCHAT_TUNNEL_ROUTES=catchall LCHAT_TUNNEL_HOST=tunnel.11ch.at LCHAT_TUNNEL_DOMAIN=11relay.com LCHAT_TUNNEL_RELAY_DOMAIN=11relay.com LCHAT_TUNNEL_MAX_RELAYS=20" ;;
  cloud)   die "cloud moves after its provisioning redesign (it calls controld on $BOX for every create) — not this verb yet" ;;
  *)       die "unknown service '$SVC' (links | fetch | push | connect | home | tunnel)" ;;
esac
: "$PKG"  # read by ops carloku deploy's own table; kept here so the row is whole
case "$SUFFIX" in ""|-[a-z0-9]*) ;; *) die "--host-suffix looks like -2 (a hyphen, then letters/digits)" ;; esac
IHOST="${APP}${SUFFIX}.$INSTANCE_DOMAIN"
ENVNAME="$SVC"
SEED_FILE="$SECRETS_DIR/carloku-seed-$SVC.db"
FACTS="$SECRETS_DIR/carloku-service-$SVC.facts"
C=(--account "$ACCOUNT" --app "$APP")
is_wild() { case " $WILD " in *" $1 "*) return 0 ;; esac; return 1; }
# Every DNS name the cutover moves: the attached names, plus *.<name> for a
# catch-all (the platform routes every label under it; DNS has to send them).
DNSNAMES="$NAMES"; for w in $WILD; do DNSNAMES="$DNSNAMES *.$w"; done

# run: the one door every write goes through — printed always, executed only
# under --apply.
run() {
  if [ -n "$APPLY" ]; then "$@"; else printf '  would run:'; printf ' %q' "$@"; echo; fi
}

on_box() { ssh -o ConnectTimeout=15 "$BOX" "$@"; }

# Secret-bearing verbs belong to the operator's own terminal: agent
# transcripts are public, and the Bitwarden unlock needs a keyboard.
own_terminal_or_die() {
  [ -n "${CARLOKU_SERVICE_TEST:-}" ] && return 0
  [ -z "${CLAUDECODE:-}" ] || die "$verb --apply is an own-terminal verb — refusing inside an agent shell (transcripts are public)"
  { [ -t 0 ] && [ -t 2 ]; } || die "$verb --apply needs a terminal (Bitwarden unlock)"
}

bw_ready() {
  [ -n "${BW_READY:-}" ] && return 0
  local st
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked) BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"; export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  bw_run 60 sync >/dev/null 2>&1 || say "  (bw sync failed — continuing on the local cache)"
  BW_READY=1
}

# note_text <exact name>: the one secure note with exactly this name.
note_text() {
  local ids n
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  [ "$n" = 1 ] || die "expected exactly one Bitwarden item named '$1' (vault contract: deploy/vault-items.sh), found $n"
  bw_run 30 get item "$ids" 2>/dev/null | jq -r '.notes // ""'
}

# ---- DNS (Eleven's DNSimple account; every service name lives there) -------
zone_of() {
  local z
  for z in $DNSIMPLE_ZONES; do case "$1" in "$z"|*."$z") echo "$z"; return ;; esac; done
}
dnsimple_token() {
  [ -n "${DNSIMPLE_TOKEN:-}" ] && return 0
  bw_ready
  DNSIMPLE_TOKEN="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null | jq -r '.login.password // empty')"
  [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token in '$BW_ITEM_DNSIMPLE' (deploy/vault-items.sh)"
}
dns() {  # dns <method> <path> [json] — the token rides curl's config on stdin, never argv
  printf 'header = "Authorization: Bearer %s"\n' "$DNSIMPLE_TOKEN" \
    | curl -fsS -K - -X "$1" "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT$2" -H "Content-Type: application/json" ${3:+-d "$3"}
}
# record_id <type> <host>: the existing record's id (or empty).
record_id() {
  local z l; z="$(zone_of "$2")"; l="${2%."$z"}"; [ "$2" = "$z" ] && l=""
  dns GET "/zones/$z/records?name=$l&type=$1&per_page=100" | jq -r --arg n "$l" '[.data[] | select(.name == $n)][0].id // empty'
}
record_content() {
  local z l; z="$(zone_of "$2")"; l="${2%."$z"}"; [ "$2" = "$z" ] && l=""
  dns GET "/zones/$z/records?name=$l&type=$1&per_page=100" | jq -r --arg n "$l" '[.data[] | select(.name == $n)][0].content // empty'
}
# upsert <type> <host> <content>: one record, TTL 60. A specific record beats
# the zone's wildcard, so this moves exactly this name; "*.<zone>" is the
# zone's wildcard record itself.
upsert() {
  local z l id body; z="$(zone_of "$2")"; l="${2%."$z"}"; [ "$2" = "$z" ] && l=""
  [ -n "$z" ] || die "$2 isn't in a zone on the Eleven DNSimple account ($DNSIMPLE_ZONES)"
  id="$(record_id "$1" "$2")"
  body="$(jq -nc --arg t "$1" --arg n "$l" --arg c "$3" '{type:$t,name:$n,content:$c,ttl:60}')"
  if [ -n "$id" ] && { [ "$1" = A ] || [ "$1" = CNAME ]; }; then dns PATCH "/zones/$z/records/$id" "$body" >/dev/null
  else dns POST "/zones/$z/records" "$body" >/dev/null; fi
}
delete_record() {
  local z id; z="$(zone_of "$2")"; id="$(record_id "$1" "$2")"
  [ -z "$id" ] || dns DELETE "/zones/$z/records/$id" >/dev/null
}

# ---- env: the note → the bundle ---------------------------------------------
# Keys the platform supplies (it starts every instance as
# `<binary> --socket <path> --db <path>`) or that only meant something on the
# box.
DROP_RE='^(ADDR|LCHAT_SOCKET|LCHAT_DB|LCHAT_[A-Z]+_DB|LCHAT_CONTROL_SOCKET|LCHAT_CONTROL_TOKEN_FILE|LCHAT_HOME_INFRASTRUCTURE_DIR|LCHAT_SERVICE)$'
# Values that are configuration, not credentials: written plain so `carlos
# env list` shows them. Everything else is sealed.
PUBLIC_RE='^(LCHAT_HOME_ORIGIN|LCHAT_HOME_STORE|LCHAT_HOME_S3_(BUCKET|REGION|PREFIX|ENDPOINT)|LCHAT_HOME_SES_REGION|LCHAT_HOME_EMAIL_FROM|LCHAT_HOME_(SIWA|GOOGLE|MICROSOFT)_CLIENT_IDS|LCHAT_HOME_GITHUB_CLIENT_ID|LCHAT_HOME_VAPID_(PUBLIC_KEY|SUBJECT)|LCHAT_PUSH_RELAY_URL|LCHAT_CLOUD_URL|LCHAT_CLOUD_DEFAULT_REGION|LCHAT_HOME_DEMO|LCHAT_DEMO_POW_BITS|LCHAT_POW_BITS|LCHAT_HOME_FX_URL|LCHAT_FETCH_POW_BITS|LCHAT_APNS_(KEY_ID|TEAM_ID|TOPIC)|LCHAT_DNSIMPLE_(CLIENT_ID|REDIRECT_URI|AUTHORIZE_URL|TOKEN_URL)|LCHAT_OAUTH_[A-Z0-9_]+_(CLIENT_ID|REDIRECT_URI|AUTHORIZE_URL|TOKEN_URL))$'

# rename_key <svc> <key>: the name the service reads on Carloku. CARLOS
# strips AWS_* from an instance's process, so home reads its own names.
rename_key() {
  case "$1:$2" in
    home:AWS_ACCESS_KEY_ID|home:AWS_SECRET_ACCESS_KEY|home:AWS_SESSION_TOKEN) echo "LCHAT_HOME_$2" ;;
    *:AWS_*) echo "" ;;  # no other service reads AWS keys; dropped
    *) echo "$2" ;;
  esac
}

# bundle_plan <svc> <env text>: one line per key to write, "<plain|secret|b64secret> <KEY>",
# in note order, with drops and renames applied. Dies naming a key whose
# value Carloku would refuse. Values never leave this function's caller.
bundle_plan() {
  local line k v nk
  while IFS= read -r line; do
    case "$line" in ""|\#*) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    [ "$k" != "$line" ] || continue
    [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "note line '${k:0:40}…' isn't KEY=VALUE"
    [[ "$k" =~ $DROP_RE ]] && continue
    nk="$(rename_key "$1" "$k")"; [ -n "$nk" ] || continue
    v="$(unquote "$v")"
    if [ "$k" = LCHAT_APNS_KEY ] && [[ "$v" == *BEGIN* ]]; then echo "b64secret $nk"; continue; fi
    case "$v" in *'"'*|*\\*) die "$k's value has a quote or backslash, which Carloku refuses (JSON?) — needs the base64 config form first (plan §4 item 2)" ;; esac
    if [[ "$nk" =~ $PUBLIC_RE ]]; then echo "plain $nk"; else echo "secret $nk"; fi
  done <<<"$2"
}
unquote() { local v="$1"; case "$v" in \"*\") v="${v#\"}"; v="${v%\"}" ;; \'*\') v="${v#\'}"; v="${v%\'}" ;; esac; printf '%s' "$v"; }
# value_of <env text> <KEY>: the (unquoted) value of the first KEY= line.
value_of() { unquote "$(printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1)"; }
# A PEM in the note may span lines (systemd reads only line one, so a
# working env holds it base64 or \n-joined); either way base64 the whole
# thing — push accepts base64 (internal/apns).
pem_b64() { local v="$1"; v="${v//\\n/$'\n'}"; printf '%s' "$v" | base64 | tr -d '\n'; }

# ---- shared reads -----------------------------------------------------------
app_region() { carlos apps list --account "$ACCOUNT" 2>/dev/null | awk -v a="$APP" '$1==a {$1="";$2=""; sub(/^ +/,""); print}'; }
instance_exists() { carlos instances list "${C[@]}" 2>/dev/null | grep -qw "$IHOST"; }
healthz_ok() {  # healthz_ok <url> [--resolve name:443:ip] — "ok <build>" from the process itself
  local body; body="$(curl -fsS --max-time 15 ${2:+--resolve "$2"} "$1/healthz" 2>/dev/null || true)"
  case "$body" in "ok "?*) return 0 ;; esac; return 1
}

case "$verb" in
plan)
  say "$SVC → app $APP (package $PKG${MODE:+, LCHAT_SERVICE=$MODE}), instance $IHOST, names: $NAMES"
  say "style: $STYLE$([ "$STYLE" = freeze ] && echo " — $UNIT stops for the window (~3–12 min incl. the certificate)")$([ -n "$SEED" ] && echo "; seeded from $BOX's /data/$DBFILE")"
  for w in $WILD; do say "$w: attached --wildcard --catchall (every *.$w reaches the instance; DNS-01 via _acme-challenge.$w CNAME → $(dig +short CNAME "_acme-challenge.$w" @1.1.1.1 2>/dev/null || true))"; done
  [ -z "$CONF" ] || say "plain config: $CONF"
  r="$(app_region)"
  if [ -z "$r" ]; then say "app: not created yet (ops carloku service app $SVC)"
  elif [[ "$r" == *"fleet ${PLACE#fleet/}"* ]]; then say "app: $r"
  else say "app: $r — NOT placed on $PLACE; a placement can never change, so this app can't be used"; fi
  if [ -n "$r" ]; then
    printf '  bundle %s plain:  ' "$ENVNAME"; carlos env list "${C[@]}" --environment "$ENVNAME" 2>/dev/null | awk 'NR>1 {printf "%s ", $1}'; echo
    printf '  bundle %s sealed: ' "$ENVNAME"; carlos secrets list "${C[@]}" --environment "$ENVNAME" 2>/dev/null | awk 'NR>1 {printf "%s ", $1}'; echo
    instance_exists && say "instance $IHOST exists" || say "instance $IHOST: not yet (cutover creates it)"
    [ -z "$RECORD_ONLY" ] || say "protection: $(carlos protection "${C[@]}" 2>/dev/null | tr '\n' ' ' || true)(cutover sets record-only on)"
  fi
  for n in $DNSNAMES; do q="$n"; [ "${n#\*.}" = "$n" ] || q="carloku-probe.${n#\*.}"; say "DNS $n → $(dig +short A "$q" @1.1.1.1 2>/dev/null | paste -sd, - || true)"; done
  if [ -n "$CONF" ]; then
    # What the box runs with, names only: anything here the bundle won't
    # carry was set on the box after this table was written.
    say "$BOX /data/$SVC.env keys: $(on_box "sudo -n /opt/lchat/lchat service env-export --names $SVC" 2>/dev/null | paste -sd' ' - || true)"
  fi
  say "$BOX: $UNIT $(on_box "sudo -n /usr/local/sbin/lchat-svc is-active $UNIT" 2>/dev/null || true); pins: $(on_box "sudo -n /opt/lchat/lchat hosts list" 2>/dev/null | grep -xF -f <(printf '%s\n' $NAMES) | paste -sd' ' - || true)"
  if [ -n "$NOTE" ] && [ -n "${BW_SESSION:-}" ]; then
    printf '  note %s → ' "$NOTE"; bundle_plan "$SVC" "$(note_text "$NOTE")" | awk '{printf "%s(%s) ", $2, $1}'; echo
  elif [ -n "$NOTE" ]; then
    say "note '$NOTE': unlock Bitwarden (BW_SESSION) to see which keys it would write — names only"
  fi
  [ -z "$SEED" ] || say "seeding needs $PLACE to have exactly ONE active box (carlos fleets) — no second box joins until every seeded service is across"
  ;;

app)
  r="$(app_region)"
  if [ -z "$r" ]; then
    say "create $APP placed on $PLACE, build probe /healthz (\"ok <build>\")"
    run carlos apps create "${C[@]}" --place "$PLACE" --build-probe /healthz
  elif [[ "$r" == *"fleet ${PLACE#fleet/}"* ]]; then
    say "$APP exists ($r)"
  else
    die "$APP exists but isn't placed on $PLACE ($r) — placement never changes; pick another app name"
  fi
  # A new app can't hold instances until they're enabled for it (the console
  # pins them under the account's own <sqid>.<apps-domain>). Re-running is
  # harmless: enable rewrites the same manifest.
  say "enable instances for $APP (channel edge)"
  run carlos instances enable "${C[@]}" --channel edge
  say "ship landed main to $APP (ops carloku deploy)"
  run "$here/ops-carloku.sh" deploy "$APP"
  ;;

env)
  [ -z "$APPLY" ] || own_terminal_or_die
  [ -n "$(app_region)" ] || die "$APP doesn't exist yet — ops carloku service app $SVC --apply first"
  plain=() ; [ -z "$MODE" ] || plain+=("LCHAT_SERVICE=$MODE")
  for kv in $CONF; do plain+=("$kv"); done
  if [ -n "$NOTE" ]; then
    if [ -z "$APPLY" ] && [ -z "${BW_SESSION:-}" ]; then
      say "dry run without Bitwarden: would read note '$NOTE' and write bundle '$ENVNAME' (unlock and re-run to see key names)"
      [ -z "$MODE" ] || echo "  would set plain: LCHAT_SERVICE=$MODE"
      for kv in $CONF; do echo "  would set plain: $kv"; done
      exit 0
    fi
    bw_ready
    text="$(note_text "$NOTE")"
    [ -n "$text" ] || die "note '$NOTE' is empty"
    if [ "$SVC" = home ]; then
      o="$(value_of "$text" LCHAT_HOME_ORIGIN)"
      [ "$o" = "https://home.elevenmessenger.com" ] || die "home's LCHAT_HOME_ORIGIN must be exactly https://home.elevenmessenger.com (the passkeys' RP ID) — fix the note first"
    fi
    planned="$(bundle_plan "$SVC" "$text")" || exit 1
  else
    text="" planned=""
  fi
  say "bundle '$ENVNAME' on $APP:"
  while read -r kind key; do
    [ -n "$key" ] || continue
    printf '  %-9s %s\n' "$kind" "$key"
  done <<<"$(printf '%s\n' "$planned"; [ -z "$MODE" ] || echo "plain LCHAT_SERVICE"; for kv in $CONF; do echo "plain $kv"; done)"
  if [ -z "$APPLY" ]; then echo "  (dry run — add --apply, in your own terminal)"; exit 0; fi
  # Plain values ride argv: they are configuration, shown by `carlos env list`.
  while read -r kind key; do
    [ "$kind" = plain ] || continue
    src="$key"; case "$key" in LCHAT_HOME_AWS_*) src="${key#LCHAT_HOME_}" ;; esac
    plain+=("$key=$(value_of "$text" "$src")")
  done <<<"$planned"
  [ "${#plain[@]}" = 0 ] || carlos env set "${C[@]}" --no-prompt --environment "$ENVNAME" "${plain[@]}" >/dev/null
  # Sealed values: one key per call, the value on stdin only.
  while read -r kind key; do
    case "$kind" in secret|b64secret) ;; *) continue ;; esac
    src="$key"; case "$key" in LCHAT_HOME_AWS_*) src="${key#LCHAT_HOME_}" ;; esac
    if [ "$kind" = b64secret ]; then
      pem_b64 "$(value_of "$text" "$src")" | carlos secrets set "${C[@]}" --environment "$ENVNAME" "$key" - >/dev/null
    else
      value_of "$text" "$src" | carlos secrets set "${C[@]}" --environment "$ENVNAME" "$key" - >/dev/null
    fi
  done <<<"$planned"
  unset text plain
  say "bundle '$ENVNAME' written (names above; values never shown)"
  ;;

cutover)
  [ -n "$TO" ] || die "usage: service cutover $SVC --to <fleet box IPv4> [--host-suffix -2] [--apply]"
  [ -z "$APPLY" ] || own_terminal_or_die
  say "cutover $SVC ($STYLE): $BOX → $IHOST on $TO; names: $NAMES"

  # 0. Preflight: everything that can fail before anything changes.
  r="$(app_region)"
  [[ "$r" == *"fleet ${PLACE#fleet/}"* ]] || die "$APP isn't created/placed on $PLACE yet (ops carloku service app $SVC)"
  ! instance_exists || die "$IHOST already exists — a failed earlier seed? pick a fresh one with --host-suffix -2 (instance hosts are never reused)"
  if [ -n "$NOTE$MODE" ]; then
    n="$( { carlos env list "${C[@]}" --environment "$ENVNAME"; carlos secrets list "${C[@]}" --environment "$ENVNAME"; } 2>/dev/null | awk 'NR>1' | grep -c . || true)"
    [ "${n:-0}" -gt 0 ] || die "bundle '$ENVNAME' on $APP is empty — ops carloku service env $SVC --apply first"
  fi
  on_box true || die "can't reach $BOX over SSH — nothing changed"
  if [ -n "$SEED" ]; then
    # The box's control binary self-updates from the release feed; one that
    # predates this service's snapshot name would fail mid-cutover.
    on_box "sudo -n /opt/lchat/lchat service 2>&1 || true" | grep -qE "[<|]$SVC[|>]" \
      || die "$BOX's /opt/lchat/lchat can't snapshot $SVC yet (older build) — wait for its self-update from the feed"
  fi
  for n in $NAMES; do [ -n "$(zone_of "$n")" ] || die "$n isn't on the Eleven DNSimple account"; done
  say "0 preflight passed"

  if [ -z "$APPLY" ]; then
    [ "$STYLE" = freeze ] && echo "  would stop $UNIT on $BOX first (freeze window starts)"
    [ -z "$SEED" ] || echo "  would snapshot $BOX:/data/$DBFILE → $SEED_FILE (0600; integrity + row counts checked)"
    echo "  would create $IHOST (environment $ENVNAME, channel edge${SEED:+, --seed-file})"
    [ -z "$RECORD_ONLY" ] || echo "  would set $APP's edge protection to record-only (no challenge can land on a tunnelled WebSocket)"
    echo "  would wait for https://$IHOST/healthz → ok <build>"
    for n in $NAMES; do
      if is_wild "$n"; then
        echo "  would attach $n --wildcard --catchall → $IHOST (TXT proof / _acme-challenge CNAME if asked), point $n and *.$n A $TO, verify both on $TO"
      else
        echo "  would attach $n → $IHOST (TXT proof if asked), point $n A $TO, verify on $TO"
      fi
    done
    [ "$STYLE" = overlap ] && echo "  would wait ${DRAIN_SECONDS}s for DNS to drain"
    echo "  would disable --now $UNIT and unpin $NAMES on $BOX (old DB stays in /data)"
    echo "  (dry run — add --apply, in your own terminal)"
    exit 0
  fi

  dnsimple_token
  umask 077; mkdir -p "$SECRETS_DIR"
  {
    echo "service=$SVC"; echo "app=$APP"; echo "instance=$IHOST"; echo "unit=$UNIT"; echo "box=$BOX"; echo "style=$STYLE"
    echo "started=$(date -u +%FT%TZ)"
    for n in $DNSNAMES; do echo "old_a $n $(record_content A "$n")"; done
  } > "$FACTS"
  say "facts for rollback → $FACTS"

  # 1. Freeze: the old copy stops taking writes before its database is read.
  if [ "$STYLE" = freeze ]; then
    say "1 stop $UNIT on $BOX (window starts $(date -u +%T)Z)"
    on_box "sudo -n /usr/local/sbin/lchat-svc stop $UNIT"
  fi

  # 2. The seed.
  seed=()
  if [ -n "$SEED" ]; then
    say "2 snapshot $BOX:/data/$DBFILE → $SEED_FILE"
    rm -f "$SEED_FILE"
    on_box "sudo -n /opt/lchat/lchat service snapshot $SVC" > "$SEED_FILE" || die "snapshot failed — nothing created$([ "$STYLE" = freeze ] && echo "; restart: ssh $BOX sudo -n /usr/local/sbin/lchat-svc start $UNIT")"
    [ "$(sqlite3 "$SEED_FILE" 'PRAGMA integrity_check' 2>/dev/null)" = ok ] || die "the snapshot failed its integrity check — nothing created"
    printf '  rows: '; for t in $(sqlite3 "$SEED_FILE" "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"); do
      printf '%s=%s ' "$t" "$(sqlite3 "$SEED_FILE" "SELECT COUNT(*) FROM \"$t\"")"; done; echo
    seed=(--seed-file "$SEED_FILE")
  fi

  # 3. The instance, from the seed, bound to its bundle.
  say "3 create $IHOST"
  carlos instances create "${C[@]}" --no-prompt --host "$IHOST" --environment "$ENVNAME" --channel edge ${seed[@]+"${seed[@]}"}
  echo "created=$(date -u +%FT%TZ)" >> "$FACTS"

  # 3b. Before any public name points here: the edge records, never
  # challenges (a challenge page can't answer a tunnelled WebSocket).
  if [ -n "$RECORD_ONLY" ]; then
    say "3b protection record-only on $APP"
    carlos protection "${C[@]}" --record-only on
  fi

  # 4. Wake it at its platform name and see the process answer.
  say "4 wait for https://$IHOST/healthz"
  deadline=$(( $(date +%s) + 900 ))
  until healthz_ok "https://$IHOST"; do
    [ "$(date +%s)" -lt "$deadline" ] || die "$IHOST isn't answering after 15m — DNS untouched; carlos logs ${C[*]} --host $IHOST; undo: ops carloku service rollback $SVC --apply"
    printf '.'; sleep 15
  done; echo

  # 5–7. Each public name: attach (proving it by TXT if asked), point, verify.
  for n in $NAMES; do
    wild=(); is_wild "$n" && wild=(--wildcard --catchall)
    say "5 attach $n ${wild[*]+${wild[*]} }→ $IHOST"
    tries=0
    until out="$(carlos domains attach "${C[@]}" --route "$IHOST" ${wild[@]+"${wild[@]}"} "$n" 2>&1)"; do
      # A wildcard claim's certificate is issued by DNS-01 through a
      # delegation CNAME the console names in its refusal ("create CNAME
      # <name> -> <target>, then retry"); it lets each try only once a
      # minute.
      cname="$(printf '%s\n' "$out" | sed -n 's/.*create CNAME \([^ ]*\) -> \([^ ,]*\), then retry.*/\1 \2/p' | head -1)"
      tries=$((tries + 1))
      if [ -z "$cname" ] || [ "$tries" -gt 5 ]; then
        printf '%s\n' "$out" >&2; die "domains attach failed — DNS untouched; undo: ops carloku service rollback $SVC --apply"
      fi
      if ! grep -qxF "cname ${cname%% *}" "$FACTS"; then
        say "  create CNAME ${cname%% *} → ${cname#* } (the wildcard certificate's DNS-01 delegation)"
        upsert CNAME "${cname%% *}" "${cname#* }" || die "couldn't create the CNAME ${cname%% *} (another record at that name? e.g. a TXT left by the router box's own DNS-01) — nothing else changed"
        echo "cname ${cname%% *}" >> "$FACTS"
      fi
      sleep 75
    done
    printf '%s\n' "$out" | sed 's/^/  /'
    proof="$(printf '%s\n' "$out" | sed -n 's/^Add:  TXT \([^ ]*\) -> \(.*\)$/\1 \2/p' | head -1)"
    if [ -n "$proof" ]; then
      pname="${proof%% *}"; pname="${pname%.}"
      upsert TXT "$pname" "${proof#* }"
      sleep 30
      carlos domains verify "${C[@]}" "$n" || die "domain proof not accepted yet — rerun: carlos domains verify --app $APP $n, then this cutover's remaining steps"
    fi
    probes="$n"
    say "6 point $n A $TO (TTL 60)"
    upsert A "$n" "$TO"
    if is_wild "$n"; then
      # The catch-all covers every label; DNS has to send them all too. A
      # label the gateway can't mint answers /healthz itself, so it proves
      # both the catch-all route and the wildcard certificate.
      say "6 point *.$n A $TO (TTL 60)"
      upsert A "*.$n" "$TO"
      probes="$n carloku-probe.$n"
    fi
    echo "pointed $n $(date -u +%FT%TZ)" >> "$FACTS"
    for p in $probes; do
      say "7 verify https://$p on $TO (the certificate is minted on first request — allow minutes)"
      deadline=$(( $(date +%s) + 900 ))
      until healthz_ok "https://$p" "$p:443:$TO"; do
        [ "$(date +%s)" -lt "$deadline" ] || die "$TO isn't serving $p after 15m — rollback: ops carloku service rollback $SVC --apply"
        printf '.'; sleep 20
      done; echo
    done
  done

  # 8. The old copy stands down; its database stays in /data untouched.
  if [ "$STYLE" = overlap ]; then
    say "8 let DNS drain ${DRAIN_SECONDS}s, then stop $UNIT"
    sleep "$DRAIN_SECONDS"
  fi
  say "8 disable $UNIT on $BOX; unpin $NAMES"
  on_box "sudo -n /usr/local/sbin/lchat-svc disable --now $UNIT"
  for n in $NAMES; do on_box "sudo -n /opt/lchat/lchat hosts unpin $n"; done
  rm -f "$SEED_FILE"
  echo "done=$(date -u +%FT%TZ)" >> "$FACTS"
  say "$SVC is on Carloku ($IHOST). Undo: ops carloku service rollback $SVC --apply. Old data: $BOX:/data/$SVC.db (kept)."
  ;;

rollback)
  [ -s "$FACTS" ] || die "no recorded cutover for $SVC ($FACTS)"
  [ -z "$APPLY" ] || own_terminal_or_die
  say "roll $SVC back onto $BOX (facts: $FACTS)"
  [ "$STYLE" = freeze ] && say "WARNING: writes $SVC took on Carloku since the flip are NOT carried back (accounts, passkeys, backups made since $(grep '^pointed' "$FACTS" | head -1 | awk '{print $3}'))"
  [ "$SVC" = tunnel ] && say "note: relay hostnames first claimed on Carloku since the flip are not carried back; live trials end again"
  on_box true || die "can't reach $BOX over SSH — nothing changed"
  # Old service first, so DNS returns to something that answers.
  say "1 enable --now $UNIT on $BOX"
  run on_box "sudo -n /usr/local/sbin/lchat-svc enable --now $UNIT"
  # The pin isn't restored: with DNS back on this box, callers here reach it
  # through public DNS anyway.
  while read -r tag n old; do
    [ "$tag" = old_a ] || continue
    if [ -n "$old" ]; then
      say "2 point $n A $old (where it was)"
      [ -z "$APPLY" ] || { dnsimple_token; upsert A "$n" "$old"; }
    else
      say "2 delete $n's A record (it rode the zone's wildcard before)"
      [ -z "$APPLY" ] || { dnsimple_token; delete_record A "$n"; }
    fi
  done < "$FACTS"
  # A delegation CNAME the cutover made would stop the router box renewing
  # its own wildcard certificate by DNS-01; it goes with the rollback.
  while read -r tag n; do
    [ "$tag" = cname ] || continue
    say "3 delete the CNAME $n (the router box renews its own wildcard certificate again)"
    [ -z "$APPLY" ] || { dnsimple_token; delete_record CNAME "$n"; }
  done < "$FACTS"
  say "the Carloku instance $(grep '^instance=' "$FACTS" | cut -d= -f2) is KEPT (deleting it would only burn its name)"
  ;;

retire)
  say "$SVC: is the old copy on $BOX fully stood down?"
  say "  $UNIT: $(on_box "sudo -n /usr/local/sbin/lchat-svc is-active $UNIT" 2>/dev/null || true), $(on_box "sudo -n /usr/local/sbin/lchat-svc is-enabled $UNIT" 2>/dev/null || true)"
  pins="$(on_box "sudo -n /opt/lchat/lchat hosts list" 2>/dev/null || true)"
  for n in $NAMES; do
    printf '  %s: DNS %s, %s\n' "$n" "$(dig +short A "$n" @1.1.1.1 2>/dev/null | paste -sd, - || true)" \
      "$(printf '%s\n' "$pins" | grep -qxF "$n" && echo "STILL PINNED on $BOX" || echo "not pinned")"
  done
  for w in $WILD; do say "  *.$w: DNS $(dig +short A "carloku-probe.$w" @1.1.1.1 2>/dev/null | paste -sd, - || true)"; done
  if [ "$SVC" = tunnel ]; then
    # The gateway's registry rows (its control host, and any try-/r- name
    # live when the unit stopped) outlive it; with DNS gone they serve
    # nothing, but they are the old copy's last trace in the router.
    rows="$(on_box "sudo -n /opt/lchat/lchat instances" 2>/dev/null | grep 'tunnel\.sock' || true)"
    if [ -n "$rows" ]; then say "  registry rows still pointing at the old gateway's socket:"; printf '%s\n' "$rows" | sed 's/^/    /'
    else say "  no registry rows point at the old gateway's socket"; fi
    say "  $BOX's router still lists $WILD for its own wildcard certificate (LCHAT_WILDCARD_DOMAINS in /data/router.env) until that is edited; its DNS-01 renewals fail while the delegation CNAME stands"
  fi
  say "data stays where it is ($BOX:/data/$DBFILE, its env, its binary) — as for moved spaces"
  ;;

*) usage ;;
esac
