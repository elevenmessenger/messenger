#!/usr/bin/env bash
# 🤖 ops carloku fleet ingress — every space reached through Carloku's edges,
# not straight at one fleet box (Phase 5 prerequisite of retiring the old
# router box: a second box can only serve a space members can reach).
#
#   ./deploy/ops carloku fleet ingress plan                     read-only: every name, where it points, what it becomes
#   ./deploy/ops carloku fleet ingress check  <host> [--to <box ip>]   read-only: TLS, /healthz, websocket, latency box vs edge
#   ./deploy/ops carloku fleet ingress cert   [--replace-challenge-txt] [--apply]     OWN TERMINAL
#   ./deploy/ops carloku fleet ingress canary <host> [--accept-cert-gap] [--apply]    OWN TERMINAL
#   ./deploy/ops carloku fleet ingress all    [--apply]                               OWN TERMINAL
#   ./deploy/ops carloku fleet ingress rollback <host|all|cert> [--apply]             OWN TERMINAL
#
# WHY. Today *.11ch.at (every space) and the custom space names point A
# records at kepler. A fleet box serves only what it holds, so a space the
# console places on a second box would be unreachable. The edges route each
# name to whichever box holds it (over the tunnel each box dials), so the
# move is: names → edges. Every member's traffic then crosses an edge and the
# tunnel, which is why one space goes first (`canary`) and is judged.
#
# ORDER (each step refuses until the one before it is done):
#   1. cert    11ch.at's claim (held by the links app, eleven-links) gets
#              --wildcard: the platform's edges mint *.11ch.at by DNS-01
#              through the delegation CNAME _acme-challenge.11ch.at the attach
#              asks for (created here, as `service cutover tunnel` did for
#              11relay.com). No traffic moves; check proves every edge
#              presents the certificate before anything else runs.
#   2. canary  one space's name → the edges; check prints the certificate each
#              edge serves, /healthz, a websocket upgrade on /ws, and the
#              latency box-direct vs edge. Judge it in the apps for a day.
#   3. all     *.11ch.at → edges; each space's own leftover A record (from
#              `fleet move`) is deleted so the wildcard governs it; the custom
#              names on the Eleven DNSimple account → edges one at a time;
#              the ones on Paul's personal account are NAMED for him.
#
# HOW A NAME POINTS. A CNAME to edge.oncarlos.com for every name that can
# hold one — the zone wildcard included. The platform's steering answers
# that name with a healthy edge near the asker; A records at the edge
# addresses would spread members across edges on three continents with no
# regard to where they are (the console's own guidance says so). An apex
# can't hold a CNAME, so an apex gets A records at every edge address.
#
# CERTIFICATES. Under 11ch.at the wildcard is already on the edges (step 1),
# so the flip has no gap and is checked BEFORE DNS moves. A custom name
# (team.elevenmessenger.com…) gets its own certificate only once DNS points
# at the edges — a 1–12 minute TLS gap for that name, one name at a time,
# which `canary` makes you accept by name (--accept-cert-gap).
#
# WHAT STAYS. The 11ch.at apex (links), fetch.11ch.at, tunnel.11ch.at and
# the box names (kepler.11ch.at…) are services or boxes, not spaces: each
# service is one instance already on kepler, and a second box joining does
# not move it, so its direct record keeps working. Moving them is a later,
# separate `canary <name>` each (the apex would need A records at every edge,
# losing the steering). Nothing two labels deep (dev mesh, *.fi.dev) is read.
#
# ROLLBACK. Every record a step replaces is written to the facts file
# (~/secrets/carloku-ingress.facts) BEFORE the change — the first recording
# of a name wins, so a re-run never records the new state as the old one.
# `rollback <host|all>` restores exactly those records. The delegation CNAME
# stays (harmless; the edges keep the wildcard) unless `rollback cert`.
#
# Dry run until --apply. DNS writes need the Eleven DNSimple token from
# Bitwarden, so --apply runs in the operator's own terminal; it rides
# curl's config on stdin, never argv. No box SSH session is opened.
set -euo pipefail
# No pathname expansion: "*.11ch.at" is a name here, never a glob.
set -f

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
APP="${CARLOKU_FLEET_APP:-eleven}"
DOMAIN="${CARLOKU_FLEET_DOMAIN:-11ch.at}"
# The app whose claim is the DOMAIN apex (`ops carloku service` table: links).
PARENT_APP="${CARLOKU_INGRESS_PARENT_APP:-eleven-links}"
EDGE_NAME="${CARLOKU_EDGE_NAME:-edge.oncarlos.com}"
BOX_IP="${CARLOKU_FLEET_BOX_IP:-77.68.125.53}"   # kepler, the box spaces sit on today
DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
DNSIMPLE_ZONES="${CARLOKU_DNSIMPLE_ZONES:-11ch.at elevenmessenger.com 11relay.com}"
AUTH_NS="${CARLOKU_INGRESS_AUTH_NS:-ns1.dnsimple-edge.com}"
FACTS="$HOME/secrets/carloku-ingress.facts"
PROBE_LABEL="carloku-probe"
RUNS="${CARLOKU_INGRESS_RUNS:-5}"
WAIT_DNS="${CARLOKU_INGRESS_WAIT_DNS:-300}"     # seconds for public DNS to follow
WAIT_CERT="${CARLOKU_INGRESS_WAIT_CERT:-900}"   # seconds for an edge certificate
POLL="${CARLOKU_INGRESS_POLL:-20}"

CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }

die() { echo "ops carloku fleet ingress: $*" >&2; exit 1; }
say() { echo "ops carloku fleet ingress: $*"; }
usage() { sed -n '5,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

step="${1:-}"; [ $# -gt 0 ] && shift
# `ingress --canary <host>` reads as `ingress canary <host>`.
[ "$step" != --canary ] || step=canary
APPLY="" ARG="" TO="$BOX_IP" ACCEPT_GAP="" REPLACE_TXT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --to) TO="${2:-}"; shift 2 ;;
    --accept-cert-gap) ACCEPT_GAP=1; shift ;;
    --replace-challenge-txt) REPLACE_TXT=1; shift ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$ARG" ] || die "one name at a time"; ARG="$1"; shift ;;
  esac
done
[ -n "$step" ] || usage

# Secret-bearing writes belong to the operator's own terminal: agent
# transcripts are public, and the Bitwarden unlock needs a keyboard.
own_terminal_or_die() {
  [ -n "${CARLOKU_INGRESS_TEST:-}" ] && return 0
  [ -z "${CLAUDECODE:-}" ] || die "$step --apply is an own-terminal verb — refusing inside an agent shell (transcripts are public)"
  { [ -t 0 ] && [ -t 2 ]; } || die "$step --apply needs a terminal (Bitwarden unlock)"
}

# ---- DNS (Eleven's DNSimple account) ----------------------------------------
zone_of() {
  local z
  for z in $DNSIMPLE_ZONES; do case "$1" in "$z"|*."$z") echo "$z"; return ;; esac; done
}
label_of() {  # <name> <zone> → the record name in that zone ("" for the apex)
  local l="${1%."$2"}"; [ "$1" = "$2" ] && l=""; printf '%s' "$l"
}
dnsimple_token() {
  [ -n "${DNSIMPLE_TOKEN:-}" ] && return 0
  if [ -z "${BW_SESSION:-}" ]; then
    BW_SESSION="$(bw_unlock_session)" && export BW_SESSION || die "couldn't unlock Bitwarden (or export DNSIMPLE_TOKEN)"
  fi
  DNSIMPLE_TOKEN="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null | jq -r '.login.password // empty')"
  [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token in '$BW_ITEM_DNSIMPLE' (deploy/vault-items.sh)"
}
dns() {  # dns <method> <path> [json] — the token rides curl's config on stdin, never argv
  printf 'header = "Authorization: Bearer %s"\n' "$DNSIMPLE_TOKEN" \
    | curl -fsS -K - -X "$1" "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT$2" -H "Content-Type: application/json" ${3:+-d "$3"}
}
# records_at <name>: "id type content" for every A, AAAA or CNAME at exactly
# this name (the things that decide where it resolves).
records_at() {
  local z l q; z="$(zone_of "$1")"; l="$(label_of "$1" "$z")"
  q="${l//\*/%2A}"
  dns GET "/zones/$z/records?name=$q&per_page=100" \
    | jq -r --arg n "$l" '.data[] | select(.name == $n and (.type == "A" or .type == "AAAA" or .type == "CNAME")) | "\(.id) \(.type) \(.content)"'
}
# set_records <name> <type> <content...>: exactly these records at <name>
# (an A/AAAA/CNAME there is deleted first — a CNAME can't share its name).
set_records() {
  local n="$1" t="$2" z l id c; shift 2
  z="$(zone_of "$n")"; l="$(label_of "$n" "$z")"
  for id in $(records_at "$n" | awk '{print $1}'); do dns DELETE "/zones/$z/records/$id" >/dev/null; done
  for c in "$@"; do
    dns POST "/zones/$z/records" "$(jq -nc --arg t "$t" --arg n "$l" --arg c "$c" '{type:$t,name:$n,content:$c,ttl:60}')" >/dev/null
  done
}
delete_records() { set_records "$1" A; }

# record_old <name>: the name's records as they are now, into the facts file —
# only the first time, so a re-run never records the new state as the old.
record_old() {
  grep -q "^old $(printf '%s' "$1" | sed 's/[.*]/\\&/g') " "$FACTS" 2>/dev/null && return 0
  local rows
  # A failed read must never be recorded as "no records": rollback would
  # then delete the name.
  rows="$(records_at "$1")" || die "couldn't read $1's records from DNSimple — it was left as it is"
  if [ -z "$rows" ]; then echo "old $1 - -" >> "$FACTS"
  else printf '%s\n' "$rows" | awk -v n="$1" '{print "old", n, $2, $3}' >> "$FACTS"; fi
}
# restore <name>: the recorded records back, nothing else at the name.
restore() {
  local n="$1" z l id t c
  z="$(zone_of "$n")"; l="$(label_of "$n" "$z")"
  for id in $(records_at "$n" | awk '{print $1}'); do dns DELETE "/zones/$z/records/$id" >/dev/null; done
  while read -r tag name t c; do
    [ "$tag" = old ] && [ "$name" = "$n" ] && [ "$t" != - ] || continue
    dns POST "/zones/$z/records" "$(jq -nc --arg t "$t" --arg n "$l" --arg c "$c" '{type:$t,name:$n,content:$c,ttl:60}')" >/dev/null
  done < "$FACTS"
}

# ---- reads that need no token -----------------------------------------------
# What the zone's own nameserver says now (no resolver cache in the way).
auth_answer() {  # <name> → "CNAME x" or "A ip,ip" or "none"
  local c a
  c="$(dig +short CNAME "$1" @"$AUTH_NS" 2>/dev/null | head -1)"
  if [ -n "$c" ]; then echo "CNAME ${c%.}"; return; fi
  a="$(dig +short A "$1" @"$AUTH_NS" 2>/dev/null | paste -sd, -)"
  if [ -n "$a" ]; then echo "A $a"; else echo none; fi
}
public_points_at_edge() {  # <name>: a public resolver already answers with the edge
  local c; c="$(dig +short CNAME "$1" @1.1.1.1 2>/dev/null | head -1)"
  [ "${c%.}" = "$EDGE_NAME" ] && return 0
  local ips; ips="$(dig +short A "$1" @1.1.1.1 2>/dev/null)"
  [ -n "$ips" ] || return 1
  local ip; for ip in $ips; do printf '%s\n' "$EDGE_IPS" | tr ' ' '\n' | grep -qxF "$ip" || return 1; done
}
# The edges' addresses, from the console's own guidance for the app's
# attached names ("An A record for <h> at <ip>, <ip> … also works").
edge_ips() {
  [ -n "${CARLOKU_EDGE_IPS:-}" ] && { echo "$CARLOKU_EDGE_IPS"; return; }
  carlos domains list --account "$ACCOUNT" --app "$APP" 2>/dev/null \
    | sed -n 's/.*An A record for [^ ]* at \([0-9., ]*\) also works.*/\1/p' | head -1 | tr -s ', ' ' ' | sed 's/ *$//'
}
steered_edge() { dig +short A "$EDGE_NAME" 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true; }
# The space names: the app's instance hosts one label under DOMAIN, and the
# custom names attached to the app (carlos domains list).
space_hosts() {
  carlos instances list --account "$ACCOUNT" --app "$APP" 2>/dev/null \
    | awk -v d=".$DOMAIN" 'NR>1 && substr($1, length($1)-length(d)+1) == d {print $1}' \
    | awk -F. -v n="$(printf '%s' "$DOMAIN" | awk -F. '{print NF}')" 'NF == n+1'
}
custom_names() {
  carlos domains list --account "$ACCOUNT" --app "$APP" 2>/dev/null \
    | awk -v d=".$DOMAIN" 'NR>1 && $1 ~ /\./ && $1 != "using" && substr($1, length($1)-length(d)+1) != d {print $1}'
}

# cert_on <ip> <servername>: the certificate an address presents for a name,
# one line: "subject | issuer | notAfter | SANs" (empty when no handshake).
cert_on() {
  # An edge with no certificate for the name can hold the handshake open;
  # perl's alarm bounds it (macOS has no timeout(1)).
  perl -e 'alarm 10; exec @ARGV' openssl s_client -connect "$1:443" -servername "$2" </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -issuer -enddate -ext subjectAltName 2>/dev/null \
    | sed -e 's/^ *//' -e '/^X509v3/d' | paste -sd'|' - | sed 's/|/ | /g' || true
}
# healthz_via <host> <ip>: strict TLS (the certificate must verify for host),
# "<code> <x-carlos-version>".
healthz_via() {
  { curl -sS --max-time 20 --resolve "$1:443:$2" -D - -o /dev/null "https://$1/healthz" 2>/dev/null || true; } \
    | awk 'NR==1 {code=$2} tolower($1)=="x-carlos-version:" {v=$2} END {gsub(/\r/,"",v); print (code?code:"000"), (v?v:"-")}'
}
wildcard_on_edge() {  # <ip>: the edge presents a verifying *.DOMAIN for an unknown label
  local c; c="$(cert_on "$1" "$PROBE_LABEL.$DOMAIN")"
  case "$c" in *"DNS:*.$DOMAIN"*) ;; *) return 1 ;; esac
  # and it verifies (the probe label has no route: any HTTP answer will do)
  curl -sS --max-time 20 --resolve "$PROBE_LABEL.$DOMAIN:443:$1" -o /dev/null "https://$PROBE_LABEL.$DOMAIN/" 2>/dev/null
}

# ---- check: one name, every way it can be reached ----------------------------
median() { sort -n | awk '{a[NR]=$1} END {if (NR==0) {print "-"; exit} m=a[int((NR+1)/2)]; printf "%.0f", m*1000}'; }
timings() {  # <host> <ip> → "connect tls ttfb total" medians in ms over RUNS (after one warm-up)
  local i out a b c d C="" T="" F="" A=""
  curl -sS --max-time 30 --resolve "$1:443:$2" -o /dev/null "https://$1/healthz" 2>/dev/null || true
  for i in $(seq 1 "$RUNS"); do
    out="$(curl -sS --max-time 20 --resolve "$1:443:$2" -o /dev/null -w '%{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}' "https://$1/healthz" 2>/dev/null || true)"
    read -r a b c d <<<"$out" || true
    # A run whose TLS never completed (appconnect 0) measured nothing.
    [ -n "${d:-}" ] && [ "$b" != 0.000000 ] || continue
    C="$C$a"$'\n'; T="$T$b"$'\n'; F="$F$c"$'\n'; A="$A$d"$'\n'
  done
  printf '%s %s %s %s\n' "$(printf '%s' "$C" | median)" "$(printf '%s' "$T" | median)" "$(printf '%s' "$F" | median)" "$(printf '%s' "$A" | median)"
}
# ws_probe <host> <ip>: an upgrade on the app's websocket path (internal/messenger/hub.go, GET
# /ws). Without a member token the app itself answers 403 "invalid invite" —
# which proves the upgrade headers crossed the edge and reached the app. With
# CARLOKU_INGRESS_WS_TOKEN_FILE (a device token, 0600, never argv) it holds a
# real socket open for CARLOKU_INGRESS_WS_HOLD seconds (default 70) and
# reports whether anything in the path closed it first.
ws_probe() {
  local h="$1" ip="$2" key code body tokf="${CARLOKU_INGRESS_WS_TOKEN_FILE:-}" hold="${CARLOKU_INGRESS_WS_HOLD:-70}" start rc
  key="$(head -c 16 /dev/urandom | base64)"
  if [ -n "$tokf" ]; then
    [ -s "$tokf" ] || { echo "token file $tokf is empty"; return 1; }
    start=$(date +%s); rc=0
    code="$(printf 'url = "https://%s/ws?token=%s"\n' "$h" "$(tr -d '\n' < "$tokf")" \
      | curl -sS -K - --http1.1 --max-time "$hold" --resolve "$h:443:$ip" -o /dev/null -w '%{http_code}' \
          -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $key" -H "Origin: https://$h" 2>/dev/null)" || rc=$?
    if [ "$code" = 101 ] && [ "$rc" = 28 ]; then echo "101, held open ${hold}s"; return 0; fi
    echo "$code, closed after $(( $(date +%s) - start ))s (curl exit $rc)"; return 1
  fi
  body="$(curl -sS --http1.1 --max-time 20 --resolve "$h:443:$ip" -w '\n%{http_code}' \
      -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $key" -H "Origin: https://$h" \
      "https://$h/ws?token=ingress-probe" 2>/dev/null || true)"
  code="$(printf '%s\n' "$body" | tail -1)"
  if [ "$code" = 403 ] && printf '%s' "$body" | grep -q 'invalid invite'; then echo "403 invalid invite (the app answered the upgrade)"; return 0; fi
  echo "$code (expected the app's 403 invalid invite)"; return 1
}

check() {
  local h="$1" ip fails=0 r edge
  say "check $h"
  echo "  DNS now: $(auth_answer "$h") (authoritative), $(dig +short A "$h" @1.1.1.1 2>/dev/null | paste -sd, -) (1.1.1.1)"
  echo "  edge protection: $(carlos protection --account "$ACCOUNT" --app "$APP" 2>/dev/null | tr '\n' ' ')"
  for ip in $EDGE_IPS; do
    r="$(healthz_via "$h" "$ip")"
    printf '  edge %-16s healthz %-14s cert: %s\n' "$ip" "$r" "$(cert_on "$ip" "$h" | cut -c1-160)"
    case "$r" in "200 "?*) ;; *) fails=$((fails + 1)) ;; esac
  done
  edge="$(steered_edge)"
  if [ -n "$edge" ]; then
    printf '  websocket via %s (steered %s): ' "$EDGE_NAME" "$edge"
    ws_probe "$h" "$edge" || fails=$((fails + 1))
    printf '  websocket via box %s: ' "$TO"; ws_probe "$h" "$TO" || true
    say "latency, median of $RUNS after a warm-up (ms: connect / tls / first byte / total)"
    printf '  box  %-16s %s\n' "$TO" "$(timings "$h" "$TO")"
    printf '  edge %-16s %s\n' "$edge" "$(timings "$h" "$edge")"
  else
    echo "  (couldn't resolve $EDGE_NAME — no websocket or latency check)"; fails=$((fails + 1))
  fi
  [ "$fails" = 0 ] || { say "$h: $fails check(s) failed through the edges"; return 1; }
  say "$h: served by every edge"
}

# wait_until <seconds> <what> <command...>
wait_until() {
  local secs="$1" what="$2" deadline; shift 2
  deadline=$(( $(date +%s) + secs ))
  until "$@"; do
    [ "$(date +%s)" -lt "$deadline" ] || { echo; return 1; }
    printf '.'; sleep "$POLL"
  done; echo
  say "$what"
}
edge_serves() { case "$(healthz_via "$1" "$(steered_edge)")" in "200 "?*) return 0 ;; esac; return 1; }

# point <name>: CNAME at the edge name (A records at every edge for an apex).
point() {
  local n="$1" z; z="$(zone_of "$n")"
  record_old "$n"
  if [ "$n" = "$z" ]; then set_records "$n" A $EDGE_IPS; else set_records "$n" CNAME "$EDGE_NAME"; fi
  echo "pointed $n $(date -u +%FT%TZ)" >> "$FACTS"
}
point_line() {  # what point would write
  local n="$1" z; z="$(zone_of "$n")"
  if [ "$n" = "$z" ]; then echo "A $EDGE_IPS"; else echo "CNAME $EDGE_NAME"; fi
}
personal_note() {  # <name>: what Paul sets by hand (zone not on the Eleven account)
  echo "  $1 — not on the Eleven DNSimple account (Paul's personal account): set it by hand to"
  echo "      CNAME $1 → $EDGE_NAME   (TTL 60; it is $(auth_answer "$1" 2>/dev/null || true) now — keep that to undo)"
  echo "      then: ./deploy/ops carloku fleet ingress check $1"
}

need_facts_dir() { umask 077; mkdir -p "$HOME/secrets"; touch "$FACTS"; }

EDGE_IPS="$(edge_ips)"

case "$step" in
plan)
  say "app $APP (account $ACCOUNT); edges: ${EDGE_IPS:-unknown} (steered name $EDGE_NAME → $(steered_edge))"
  echo "  edge protection on $APP: $(carlos protection --account "$ACCOUNT" --app "$APP" 2>/dev/null | tr '\n' ' ')"
  echo "    (a challenge page would break the native apps, bots and websockets — the canary's check is the probe)"
  say "1. cert: $DOMAIN's claim on $PARENT_APP with --wildcard"
  echo "  claim: $(carlos domains list --account "$ACCOUNT" --app "$PARENT_APP" 2>/dev/null | awk -v d="$DOMAIN" '$1==d' | cut -c1-120)"
  echo "  _acme-challenge.$DOMAIN: CNAME $(dig +short CNAME "_acme-challenge.$DOMAIN" @"$AUTH_NS" 2>/dev/null | head -1) TXT $(dig +short TXT "_acme-challenge.$DOMAIN" @"$AUTH_NS" 2>/dev/null | paste -sd' ' -)"
  for ip in $EDGE_IPS; do
    if wildcard_on_edge "$ip"; then echo "  edge $ip: presents *.$DOMAIN"; else echo "  edge $ip: no *.$DOMAIN yet"; fi
  done
  say "2. canary: $(grep '^canary ' "$FACTS" 2>/dev/null | tail -1 || true)"
  [ -n "$(grep '^canary ' "$FACTS" 2>/dev/null || true)" ] || echo "  none yet — ingress canary <one space's name>"
  say "3. all: *.$DOMAIN $(auth_answer "*.$DOMAIN") → $(point_line "*.$DOMAIN")"
  n_sp="$(space_hosts | grep -c . || true)"
  if [ -n "${DNSIMPLE_TOKEN:-}" ]; then
    for h in $(space_hosts); do
      rows="$(records_at "$h" | awk '{print $2, $3}' | paste -sd, -)"
      [ -z "$rows" ] || echo "  $h has its own record ($rows) — deleted so *.$DOMAIN governs it"
    done
  else
    # A record of a space's own can't be told from the wildcard's answer by
    # DNS when both name the same box; only the API can (all --apply lists them).
    echo "  $n_sp space(s) under $DOMAIN; each one's own record (fleet move wrote one per space) is deleted so *.$DOMAIN governs it — names listed with DNSIMPLE_TOKEN set, or by all --apply"
  fi
  for n in $(custom_names); do
    if [ -n "$(zone_of "$n")" ]; then echo "  $n $(auth_answer "$n") → CNAME $EDGE_NAME (TLS gap while its certificate is minted)"
    else personal_note "$n"; fi
  done
  say "kept as they are (services and boxes; reasons in this script's header):"
  for n in "$DOMAIN" "fetch.$DOMAIN" "tunnel.$DOMAIN" "kepler.$DOMAIN" "elevenbox.$DOMAIN"; do echo "  $n $(auth_answer "$n")"; done
  [ -s "$FACTS" ] && say "facts so far ($FACTS):" && sed 's/^/  /' "$FACTS"
  true
  ;;

check)
  [ -n "$ARG" ] || die "usage: ingress check <host> [--to <box ip>]"
  check "$ARG"
  ;;

cert)
  [ -z "$APPLY" ] || own_terminal_or_die
  route="$(carlos domains list --account "$ACCOUNT" --app "$PARENT_APP" 2>/dev/null | awk -v d="$DOMAIN" '$1==d {print $2}')"
  [ -n "$route" ] || die "$DOMAIN isn't attached to $PARENT_APP (carlos domains list --app $PARENT_APP) — the wildcard goes on the apex's own claim"
  say "cert: $DOMAIN's claim on $PARENT_APP (route $route) gets --wildcard (no --catchall: every label keeps its own route)"
  if [ -z "$APPLY" ]; then
    echo "  would run: carlos domains attach --account $ACCOUNT --app $PARENT_APP --route $route --wildcard $DOMAIN"
    echo "  would create the delegation CNAME the attach names (_acme-challenge.$DOMAIN → the platform's zone); refuses over a TXT there unless --replace-challenge-txt"
    echo "  would wait (up to $((WAIT_CERT / 60)) min) until every edge (${EDGE_IPS:-?}) presents *.$DOMAIN"
    echo "  (dry run — add --apply, in your own terminal)"; exit 0
  fi
  dnsimple_token; need_facts_dir
  tries=0
  until out="$(carlos domains attach --account "$ACCOUNT" --app "$PARENT_APP" --route "$route" --wildcard "$DOMAIN" 2>&1)"; do
    # The console names the delegation in its refusal ("create CNAME <name>
    # -> <target>, then retry") and lets each try only once a minute.
    cname="$(printf '%s\n' "$out" | sed -n 's/.*create CNAME \([^ ]*\) -> \([^ ,]*\), then retry.*/\1 \2/p' | head -1)"
    tries=$((tries + 1))
    if [ -z "$cname" ] || [ "$tries" -gt 5 ]; then printf '%s\n' "$out" >&2; die "domains attach failed — nothing pointed anywhere"; fi
    cn="${cname%% *}"; cn="${cn%.}"
    if ! grep -qxF "cname $cn" "$FACTS"; then
      z="$(zone_of "$cn")"; l="$(label_of "$cn" "$z")"
      other="$(dns GET "/zones/$z/records?name=$l&per_page=100" | jq -r --arg n "$l" '.data[] | select(.name == $n and .type != "CNAME") | "\(.id) \(.type) \(.content)"')"
      if [ -n "$other" ]; then
        # A TXT here is an ACME challenge left by a box's own DNS-01 (the old
        # router renewed *.11ch.at this way); a CNAME can't share the name.
        [ -n "$REPLACE_TXT" ] || die "$cn already holds $(printf '%s\n' "$other" | awk '{print $2}' | paste -sd, -) record(s) — a box's own DNS-01 challenge? If nothing renews through it any more, rerun with --replace-challenge-txt"
        printf '%s\n' "$other" | while read -r id t c; do echo "removed $cn $t $c" >> "$FACTS"; dns DELETE "/zones/$z/records/$id" >/dev/null; done
      fi
      say "  create CNAME $cn → ${cname#* } (the wildcard certificate's DNS-01 delegation)"
      dns POST "/zones/$z/records" "$(jq -nc --arg n "$l" --arg c "${cname#* }" '{type:"CNAME",name:$n,content:$c,ttl:60}')" >/dev/null
      echo "cname $cn" >> "$FACTS"
    fi
    sleep 75
  done
  printf '%s\n' "$out" | sed 's/^/  /'
  all_edges_wild() { local ip; for ip in $EDGE_IPS; do wildcard_on_edge "$ip" || return 1; done; }
  [ -n "$EDGE_IPS" ] || die "no edge addresses (carlos domains list --app $APP guidance) — set CARLOKU_EDGE_IPS"
  wait_until "$WAIT_CERT" "every edge presents *.$DOMAIN" all_edges_wild \
    || die "not every edge presents *.$DOMAIN after $((WAIT_CERT / 60)) min — nothing pointed anywhere; carlos domains list --app $PARENT_APP"
  echo "cert $DOMAIN $(date -u +%FT%TZ)" >> "$FACTS"
  say "next: ingress canary <one space's name>.$DOMAIN"
  ;;

canary)
  h="$ARG"; [ -n "$h" ] || die "usage: ingress canary <host> [--accept-cert-gap] [--apply]"
  [ -z "$APPLY" ] || own_terminal_or_die
  z="$(zone_of "$h")"
  say "canary $h → the edges"
  if [ -z "$z" ]; then personal_note "$h"; check "$h" || true; exit 0; fi
  # Before DNS moves: does every edge already serve it with a valid
  # certificate? Under DOMAIN it must (the wildcard); elsewhere it can't yet.
  [ -n "$EDGE_IPS" ] || die "no edge addresses (carlos domains list --app $APP guidance) — set CARLOKU_EDGE_IPS"
  ready=1; for ip in $EDGE_IPS; do case "$(healthz_via "$h" "$ip")" in "200 "?*) ;; *) ready="" ;; esac; done
  if [ -z "$ready" ]; then
    case "$h" in
      *."$DOMAIN") die "the edges don't serve $h with a valid certificate yet — ingress cert --apply first (nothing changed)" ;;
    esac
    [ -n "$ACCEPT_GAP" ] || die "the edges have no certificate for $h until DNS points there: members see a TLS error for ~1–12 min. Accept it with --accept-cert-gap (nothing changed)"
    say "  accepted: a TLS gap for $h while an edge mints its certificate"
  fi
  if [ -z "$APPLY" ]; then
    echo "  now: $(auth_answer "$h") → would set $(point_line "$h") (TTL 60), old records to $FACTS"
    echo "  would wait for public DNS and a valid certificate through $EDGE_NAME, then run: ingress check $h"
    echo "  (dry run — add --apply, in your own terminal)"; exit 0
  fi
  dnsimple_token; need_facts_dir
  point "$h"
  say "  $h → $(point_line "$h")"
  wait_until "$WAIT_DNS" "public DNS answers with the edge" public_points_at_edge "$h" \
    || say "  1.1.1.1 still answers the old record (cached) — carrying on; the check pins addresses itself"
  wait_until "$WAIT_CERT" "$h served through $EDGE_NAME" edge_serves "$h" \
    || die "$h isn't served through the edges after $((WAIT_CERT / 60)) min — undo: ingress rollback $h --apply"
  if check "$h"; then echo "canary $h ok $(date -u +%FT%TZ)" >> "$FACTS"
  else die "$h failed a check through the edges — undo: ingress rollback $h --apply"; fi
  say "judge $h in the apps (web, iPhone, Mac, its bots) for a day; then: ingress all. Undo: ingress rollback $h --apply"
  ;;

all)
  [ -z "$APPLY" ] || own_terminal_or_die
  # What must already hold. Under --apply each one stops the verb before
  # anything changes; a dry run names them and carries on.
  blockers=""
  [ -n "$EDGE_IPS" ] || blockers="$blockers; no edge addresses (carlos domains list --app $APP guidance, or CARLOKU_EDGE_IPS)"
  grep -q '^canary .* ok ' "$FACTS" 2>/dev/null || blockers="$blockers; no canary has passed (ingress canary <host> --apply)"
  for ip in $EDGE_IPS; do wildcard_on_edge "$ip" || blockers="$blockers; edge $ip doesn't present *.$DOMAIN (ingress cert --apply)"; done
  if [ -n "$blockers" ]; then
    [ -z "$APPLY" ] || die "not yet — nothing changed: ${blockers#; }"
    say "would refuse under --apply: ${blockers#; }"
  fi
  say "all space names → the edges$(grep '^canary .* ok ' "$FACTS" 2>/dev/null | tail -1 | awk '{print " (canary passed: " $2 ")"}')"
  [ -z "$APPLY" ] || { dnsimple_token; need_facts_dir; }
  # 1. The zone wildcard: every space without a record of its own.
  say "1 *.$DOMAIN: $(auth_answer "*.$DOMAIN") → $(point_line "*.$DOMAIN")"
  [ -z "$APPLY" ] || point "*.$DOMAIN"
  # 2. Spaces still carrying their own record (fleet move wrote one per
  #    space) lose it, so the wildcard governs them. Each is checked through
  #    an edge first; one the edge can't serve is left alone and named.
  if [ -z "$APPLY" ] && [ -z "${DNSIMPLE_TOKEN:-}" ]; then
    say "2 each space's own record is deleted (after a check through an edge) — the names need the DNSimple API: --apply lists them as it goes"
  else
    for h in $(space_hosts); do
      rows="$(records_at "$h")"
      [ -n "$rows" ] || continue
      case "$(healthz_via "$h" "$(steered_edge)")" in
        "200 "?*) ;;
        *) say "2 $h: NOT served through the edges — its own record is left in place; ingress check $h"; continue ;;
      esac
      say "2 $h: delete its own record ($(printf '%s\n' "$rows" | awk '{print $2, $3}' | paste -sd, -)) — *.$DOMAIN takes it"
      [ -z "$APPLY" ] || { record_old "$h"; delete_records "$h"; echo "pointed $h $(date -u +%FT%TZ)" >> "$FACTS"; }
    done
  fi
  # 3. Custom names: one at a time, each waiting for its certificate.
  for n in $(custom_names); do
    if [ -z "$(zone_of "$n")" ]; then personal_note "$n"; continue; fi
    if public_points_at_edge "$n" && edge_serves "$n"; then say "3 $n already reaches the edges"; continue; fi
    say "3 $n: $(auth_answer "$n") → $(point_line "$n") (TLS gap while its certificate is minted)"
    [ -n "$APPLY" ] || continue
    point "$n"
    wait_until "$WAIT_CERT" "$n served through $EDGE_NAME" edge_serves "$n" \
      || die "$n isn't served through the edges after $((WAIT_CERT / 60)) min — undo it alone: ingress rollback $n --apply"
  done
  say "kept: $DOMAIN, fetch.$DOMAIN, tunnel.$DOMAIN and the box names (services and boxes, not spaces)"
  [ -n "$APPLY" ] || { echo "  (dry run — add --apply, in your own terminal)"; exit 0; }
  echo "all $(date -u +%FT%TZ)" >> "$FACTS"
  say "done. Undo: ingress rollback all --apply"
  ;;

rollback)
  [ -n "$ARG" ] || die "usage: ingress rollback <host|all|cert> [--apply]"
  [ -s "$FACTS" ] || die "nothing recorded ($FACTS)"
  [ -z "$APPLY" ] || own_terminal_or_die
  [ -z "$APPLY" ] || dnsimple_token
  if [ "$ARG" = cert ]; then
    while read -r tag n; do
      [ "$tag" = cname ] || continue
      say "delete the delegation CNAME $n (the edges keep their *.$DOMAIN until it expires, then fall back to per-name certificates)"
      [ -z "$APPLY" ] || { z="$(zone_of "$n")"; for id in $(dns GET "/zones/$z/records?name=$(label_of "$n" "$z")&type=CNAME" | jq -r '.data[].id'); do dns DELETE "/zones/$z/records/$id" >/dev/null; done; }
    done < "$FACTS"
    [ -n "$APPLY" ] || echo "  (dry run — add --apply, in your own terminal)"
    exit 0
  fi
  names="$(awk '$1=="old" {print $2}' "$FACTS" | awk '!seen[$0]++')"
  [ "$ARG" = all ] || names="$(printf '%s\n' "$names" | grep -xF "$ARG" || true)"
  [ -n "$names" ] || die "no recorded records for $ARG in $FACTS"
  for n in $names; do
    say "restore $n: $(awk -v n="$n" '$1=="old" && $2==n {printf "%s %s ", $3, $4}' "$FACTS")"
    [ -z "$APPLY" ] || restore "$n"
  done
  [ -n "$APPLY" ] || { echo "  (dry run — add --apply, in your own terminal)"; exit 0; }
  echo "rolledback $ARG $(date -u +%FT%TZ)" >> "$FACTS"
  say "restored. The delegation CNAME stays (ingress rollback cert removes it). Paul's personal-account names: set back by hand to what the plan printed."
  ;;

*) usage ;;
esac
