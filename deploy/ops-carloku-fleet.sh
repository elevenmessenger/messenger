#!/usr/bin/env bash
# 🤖 ops carloku fleet — our own boxes as an Eleven-owned Carloku fleet
# (migration phase 2, docs/carlos-deploy.md). Paul's call (2026-10-01): the
# existing boxes are REUSED, never converted in place — a box is drained,
# reinstalled clean, joined to the fleet, and spaces move back onto it one
# host at a time by DNS.
#
#   ./deploy/ops carloku fleet plan                    read-only: every parked space + where its DNS points
#   ./deploy/ops carloku fleet create   [--apply]      the `eleven` fleet on Carloku (no app yet — see place)
#   ./deploy/ops carloku fleet add-box  <label> [--apply]   register a box; its token goes to ~/secrets, never stdout
#   ./deploy/ops carloku fleet host-env <label>        the box's /etc/carlos/host.env (non-secret lines + what to add)
#   ./deploy/ops carloku fleet secrets-key [--apply]   mint the fleet's secrets key (~/secrets) + register its public half
#   ./deploy/ops carloku fleet install  <label> --box <ssh target> [--apply]
#                                                      CARLOS onto a freshly reinstalled box: binary, config, bootstrap
#   ./deploy/ops carloku fleet place    [--apply]      create the app ON the fleet — after the first box joined
#   ./deploy/ops carloku fleet blobs-on --box <ssh alias> [--apply]
#                                                      every space on a router box: uploads to S3 (blobs/{host})
#   ./deploy/ops carloku fleet app-env  [--urls] [--apply]
#                                                      the app's default bundle: upload store (sealed key) and
#                                                      the fetch + push relay URLs every space shares (--urls: those alone)
#   ./deploy/ops carloku fleet move     <host> --box <ssh alias> --to <ip> [--apply]
#                                                      one space: off our router, onto the fleet box, by DNS
#   ./deploy/ops carloku fleet rollback <host> --box <ssh alias> [--apply]
#   ./deploy/ops carloku fleet point    <host> --to <ip> [--apply]   one A record (Eleven DNSimple zones) at a box
#   ./deploy/ops carloku fleet point-wildcard --to <ip> [--box <alias>] [--apply]
#                                                      *.11ch.at at a fleet box, each name the box still serves pinned first
#   ./deploy/ops carloku fleet move-domain <custom host> --as <label> --box <ssh alias> --to <ip> [--apply]
#                                                      a space on its own domain: becomes <label>.11ch.at with the
#                                                      custom name attached, so members keep the address (and keys)
#                                                      undo a move: DNS back, lchat readopt, record deleted
#   ./deploy/ops carloku fleet ingress <plan|check|cert|canary|all|rollback> …
#                                                      space names through the platform's edges, not one box
#                                                      (canary first; writes: own terminal — ops-carloku-ingress.sh)
#
# ORDER (found by `plan`, 2026-10-26): every space's A record points at
# elevenbox; kepler serves none directly (it is a mesh peer). So kepler goes
# FIRST — check no space is homed on it (`lchat instances` / home_region),
# reinstall it clean, join it as the first fleet box, then `move` spaces off
# elevenbox onto it one at a time. elevenbox empties without a drain step and
# is reinstalled last, as the second fleet box.
#
# Every verb that writes is a DRY RUN until --apply: it prints exactly what it
# would do and stops. Read the plan, then add --apply.
#
# Why a space can move with no data copy: Eleven's activator and the CARLOS
# activator (ported from it) park a space at the same keys —
# s3://<bucket>/<prefix>/<host>/ — under the same litestream S3 lease
# (lock.json beside the replica, 15-minute TTL). So the fleet box restores what
# our router parked, and the lease means the two can never both be writing.
# `move` therefore refuses to flip DNS while the lease is still held.
#
# ROLLBACK: `fleet rollback <host> --box <alias>` undoes a move — the A
# record goes (the wildcard takes the space back), `lchat readopt` restores
# the route on the old box from its KEPT env (losslessly: add-instance would
# rewrite it), with the route facts `move` recorded, and the Carloku record is
# deleted. `move` still refuses a space that isn't flagged as a canary until
# a drill has proven the round trip (CARLOKU_MOVE_REAL=1 overrides,
# deliberately): the first moves are drills on a canary created on the
# production box with
# `LCHAT_CANARY_BOX=elevenbox LCHAT_CANARY_DOMAIN=11ch.at ops canary create`.
#
# The Carloku deployment's own values, public and the same for every box:
#   CARLOKU_TUNNEL_URL      the edge's tunnel hostname a fleet box dials (armed
#                           2026-11-07: carlosframework/carloku-infrastructure#33)
#   CARLOKU_RELEASE_PUBKEY  the root release public key a box verifies every
#                           release pointer against. Nothing publishes it: it
#                           was derived (2026-11-07) from the private seed in
#                           the flagship account's SSM /carlos/release-key,
#                           in the operator's own terminal. A wrong value fails
#                           closed — the box refuses to adopt any release.
# And one input only the Carloku operator can act on:
#   the app's instance domain (11ch.at) — `carlos instances enable -domain`
#                       works in store mode only (deployment-bucket creds), so
#                       `create` prints that one command for the operator.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
# Fleet names are GLOBAL across every Carloku account and can never be reused.
FLEET="${CARLOKU_FLEET:-eleven}"
APP="${CARLOKU_FLEET_APP:-eleven}"
DOMAIN="${CARLOKU_FLEET_DOMAIN:-11ch.at}"
BUCKET="${LCHAT_HIBERNATE_BUCKET:-eleven-prod-instances-427880590669}"
PREFIX="${LCHAT_HIBERNATE_PREFIX:-prod}"
REGION="${LCHAT_HIBERNATE_REGION:-eu-west-1}"
AWS_PROFILE_NAME="${CARLOKU_AWS_PROFILE:-eleven-dev}"
# DNS moves go through the Eleven DNSimple account; zones elsewhere (the
# family domain, chat.paulca.com) are Paul's personal account and move by hand.
DNSIMPLE_ACCOUNT="${DNSIMPLE_ACCOUNT:-176940}"
DNSIMPLE_ZONES="${CARLOKU_DNSIMPLE_ZONES:-11ch.at elevenmessenger.com}"
TUNNEL_URL="${CARLOKU_TUNNEL_URL:-https://tunnel.carloku.com}"
RELEASE_PUBKEY="${CARLOKU_RELEASE_PUBKEY:-1UO2n4AuOdFSt9dunsZVA0xz8z9yXgyTR5RH3scu0TM=}"
# carlosframework's release-signing key for SHA256SUMS.txt (platform README
# § Releasing): the box checks the binary it downloads against it.
CARLOS_RELEASES_PUBKEY="R+EO3qQ47VsuKl9Qq/pkDXBucPYvzp5lU2ut4zpnJPc="
# Local secret files, all 0600 under ~/secrets, never printed.
SECRETS_KEY_FILE="$HOME/secrets/carloku-fleet-$FLEET-secrets.env"
AWS_CREDS_FILE="$HOME/secrets/carloku-fleet-$FLEET-aws.credentials"
# Uploads (blobs) live beside the databases in the same bucket, one prefix per
# space. The router fleet reaches them with the activator's inherited AWS
# credentials; on Carloku the platform strips AWS_* from a space's process,
# so the app carries its own key: IAM user eleven-app-blobs, blobs/* only
# (infra/prod/hibernate.tf).
BLOB_PREFIX="blobs/{host}"
BLOB_KEY_FILE="$HOME/secrets/eleven-app-blobs-aws.credentials"
# What every space reads from the default bundle, so cloud never writes them
# per space (docs/cloud-on-carloku.md § Create).
FETCH_URL="${CARLOKU_FETCH_URL:-https://fetch.11ch.at}"
PUSH_RELAY_URL="${CARLOKU_PUSH_RELAY_URL:-https://push.elevenmessenger.com}"

CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }

die() { echo "ops carloku fleet: $*" >&2; exit 1; }
say() { echo "ops carloku fleet: $*"; }
usage() { sed -n '8,33p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
[ "$verb" = ingress ] && exec "$here/ops-carloku-ingress.sh" "$@"
APPLY="" BOX="" TO="" ARG="" AS="" WITH_DNS="" OPEN_WEB="" URLS_ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --box) BOX="${2:-}"; shift 2 ;;
    --to) TO="${2:-}"; shift 2 ;;
    --as) AS="${2:-}"; shift 2 ;;
    --dns) WITH_DNS=1; shift ;;
    --open-web) OPEN_WEB=1; shift ;;
    --urls) URLS_ONLY=1; shift ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) ARG="$1"; shift ;;
  esac
done

# run: the one door every write goes through — printed always, executed only
# under --apply.
run() {
  if [ -n "$APPLY" ]; then "$@"; else printf '  would run:'; printf ' %q' "$@"; echo; fi
}

aws_() {
  if [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then aws --region "$REGION" "$@"
  else aws --profile "$AWS_PROFILE_NAME" --region "$REGION" "$@"; fi
}

# lease_held <host>: is a writer still holding this space? lock.json exists
# while a lease is live; an expired one is ignored by the next acquirer, so
# compare its expiry rather than its mere presence.
lease_held() {
  local raw exp
  raw="$(aws_ s3 cp "s3://$BUCKET/$PREFIX/$1/lock.json" - 2>/dev/null || true)"
  [ -n "$raw" ] || return 1
  exp="$(printf '%s' "$raw" | jq -r '.expires_at // .expiresAt // empty' 2>/dev/null || true)"
  [ -n "$exp" ] || return 0   # unreadable lease: assume held (fail closed)
  python3 - "$exp" <<'PY'
import sys, datetime
e = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
sys.exit(0 if e > datetime.datetime.now(datetime.timezone.utc) else 1)
PY
}

zone_of() {  # <host> → its DNSimple zone (one of DNSIMPLE_ZONES), or empty
  local z
  for z in $DNSIMPLE_ZONES; do case "$1" in *."$z") echo "$z"; return ;; esac; done
}

dnsimple_token() {
  [ -n "${DNSIMPLE_TOKEN:-}" ] && return 0
  local json
  json="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null || true)"
  if [ -z "$json" ] && [ -z "${BW_SESSION:-}" ]; then
    BW_SESSION="$(bw_unlock_session)" && export BW_SESSION || die "couldn't unlock Bitwarden (or export DNSIMPLE_TOKEN)"
    json="$(bw_run 30 get item "$BW_ITEM_DNSIMPLE" 2>/dev/null || true)"
  fi
  DNSIMPLE_TOKEN="$(printf '%s' "$json" | jq -r '.login.password // empty')"
  [ -n "$DNSIMPLE_TOKEN" ] || die "no DNSimple token in '$BW_ITEM_DNSIMPLE' (deploy/vault-items.sh)"
}

dns() {  # dns <method> <path> [json] — DNSimple v2, Eleven account
  curl -fsS -X "$1" "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT$2" \
    -H "Authorization: Bearer $DNSIMPLE_TOKEN" -H "Content-Type: application/json" ${3:+-d "$3"}
}

# host_env <label>: the box's non-secret host.env lines. One copy, used by
# both host-env (to read) and install (to write), so they can't drift.
host_env() {
  cat <<EOF
# /etc/carlos/host.env — fleet box $FLEET/$1 (written by ops carloku fleet)
AWS_SHARED_CREDENTIALS_FILE=/etc/carlos/credentials
CARLOS_FLEET=$FLEET
CARLOS_FLEET_BOX=$1
CARLOS_REGION=fleet/$FLEET
CARLOS_STATUS_PREFIX=fleets/$FLEET/
CARLOS_RELEASE_PUBKEY=$RELEASE_PUBKEY
CARLOS_TUNNEL_URL=$TUNNEL_URL
CARLOS_TUNNEL_NAME=$FLEET/$1
# Park spaces exactly where Eleven's router parked them.
CARLOS_HIBERNATE_BUCKET=$BUCKET
CARLOS_HIBERNATE_REGION=$REGION
CARLOS_HIBERNATE_PREFIX=$PREFIX
CARLOS_LAYOUT_DEFAULT=flat
# Never set CARLOS_HOST_CLAIM (it moves leases under g-* generations) or
# PLATFORM_APPS_DOMAIN (it orders wildcards our DNSimple token can't issue).
EOF
  if [ -n "$WITH_DNS" ]; then
    cat <<EOF
# Wildcard certs for our zones (needs CARLOS_DNSIMPLE_TOKEN); without these
# the box issues per-host certs over HTTP-01 instead.
CARLOS_DNS_PROVIDER=dnsimple
CARLOS_WILDCARD_DOMAINS=$DNSIMPLE_ZONES
EOF
  fi
}

# Zones outside the Eleven DNSimple account (the operator's personal domains)
# go through the local `dnsimple` CLI, using a saved auth context (default
# "production" — see `dnsimple auth list`). Nothing about those zones is
# named here: the CLI's own zone list decides.
PERSONAL_DNS_CONTEXT="${CARLOKU_PERSONAL_DNS_CONTEXT:-production}"
pdns() { dnsimple --context "$PERSONAL_DNS_CONTEXT" "$@"; }
personal_zone_of() {  # <host> → the longest zone in the personal account that contains it
  pdns zones list --all --format '{{range .}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null \
    | awk -v h="$1" '{ if (h == $0 || substr(h, length(h)-length($0)) == "." $0) print length($0), $0 }' \
    | sort -rn | awk 'NR==1 {print $2}'
}

# dns_record <type> <host> <content>: create-or-update one record (TTL 60).
# A specific record beats the zone's wildcard, so it moves exactly this name.
# Eleven zones via the API (Bitwarden token); anything else via the CLI.
dns_record() {
  local t="$1" h="$2" c="$3" z l existing body
  z="$(zone_of "$h")"
  if [ -n "$z" ]; then
    l="${h%."$z"}"; [ "$h" = "$z" ] && l=""
    dnsimple_token
    existing="$(dns GET "/zones/$z/records?name=$l&type=$t" | jq -r '.data[0].id // empty')"
    body="$(jq -nc --arg t "$t" --arg n "$l" --arg c "$c" '{type:$t,name:$n,content:$c,ttl:60}')"
    if [ -n "$existing" ] && [ "$t" = A ]; then dns PATCH "/zones/$z/records/$existing" "$body" >/dev/null
    else dns POST "/zones/$z/records" "$body" >/dev/null; fi
    return
  fi
  command -v dnsimple >/dev/null || die "$h isn't on the Eleven DNSimple account and there's no dnsimple CLI to reach its zone — set its $t record by hand"
  z="$(personal_zone_of "$h")"
  [ -n "$z" ] || die "no zone for $h in DNSimple context '$PERSONAL_DNS_CONTEXT' (dnsimple auth list) — set its $t record by hand"
  l="${h%."$z"}"; [ "$h" = "$z" ] && l=""
  existing="$(pdns records list "$z" --all --format '{{range .}}{{.ID}} {{.Type}} {{.Name}}{{"\n"}}{{end}}' | awk -v t="$t" -v n="$l" '$2==t && $3==n {print $1; exit}')"
  if [ -n "$existing" ] && [ "$t" = A ]; then
    pdns records update "$z" "$existing" --content "$c" --ttl 60 >/dev/null
  else
    pdns records create "$z" --type "$t" --name "$l" --content "$c" --ttl 60 >/dev/null
  fi
}
upsert_a() { dns_record A "$1" "$2"; }

# adopt_disk_apps <host> <exported env>: a space's sideloaded mini-apps
# (LCHAT_APPS_DIR, a dev tool — *.js files on the old box's disk) would be
# left behind by a move. Install each into the space's own database (the
# admin console's PUT; the DB copy is authoritative, so members see no
# change) while the space is still served on the old box, so it travels.
adopt_disk_apps() {
  local host="$1" env="$2" dir tok f name
  dir="$(printf '%s\n' "$env" | sed -n 's/^LCHAT_APPS_DIR=//p')"
  [ -n "$dir" ] || return 0
  tok="$(printf '%s\n' "$env" | sed -n 's/^LCHAT_ADMIN_TOKEN=//p')"
  for f in $(ssh "$BOX" "ls '$dir'/*.js 2>/dev/null"); do
    name="$(basename "$f" .js)"
    if [ -z "$APPLY" ]; then echo "  would install sideloaded app '$name' into $host's database"; continue; fi
    ssh "$BOX" "cat '$f'" | jq -Rs '{source: .}' \
      | curl -fsS -m 30 -o /dev/null -X PUT -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' \
          --data-binary @- "https://$host/api/admin/apps/$name" \
      || die "couldn't install sideloaded app '$name' into $host — nothing moved"
    say "  sideloaded app '$name' installed into $host's database"
  done
}

case "$verb" in

plan)
  # Read-only. The inventory phase 2 moves, in the order to move it (least
  # busy first is a human call — this lists what exists and where it points).
  say "parked spaces under s3://$BUCKET/$PREFIX/ and their A records:"
  aws_ s3 ls "s3://$BUCKET/$PREFIX/" | awk '/PRE/ {sub("/","",$2); print $2}' | grep -v '^mesh$' | while read -r h; do
    a="$(dig +short A "$h" | tr '\n' ' ')"
    note=""
    if [ -z "$(zone_of "$h")" ]; then note="  (zone not on the Eleven DNSimple account — moves by hand)"
    elif [ "$(zone_of "$h")" != "$DOMAIN" ]; then note="  (exact name — carlos domains attach)"; fi
    printf '  %-44s %s%s\n' "$h" "${a:-no A record}" "$note"
  done
  ;;

create)
  say "fleet $FLEET (account $ACCOUNT, bucket $BUCKET) and app $APP placed on it"
  if carlos fleets ls --account "$ACCOUNT" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$FLEET"; then
    say "fleet $FLEET already exists"
  else
    run carlos fleets create --account "$ACCOUNT" --bucket "$BUCKET" "$FLEET"
  fi
  # The app is NOT created here. The console records a new fleet in its
  # never-reuse hostname history when its FIRST box is added, and refuses to
  # place anything on an unrecorded fleet — while an app's placement can never
  # change once the app exists. So: create, add-box, then place.
  say "next: fleet add-box <label> (the first box records the fleet), then fleet place"
  ;;

place)
  say "create app $APP placed on fleet/$FLEET"
  run carlos apps create --account "$ACCOUNT" --app "$APP" --place "fleet/$FLEET"
  echo
  say "spaces keep their $DOMAIN names: the app's instance domain is set in STORE mode only — for the Carloku operator, once:"
  echo "  carlos instances enable --account $ACCOUNT --app $APP --domain $DOMAIN --channel edge   # with CARLOS_DEPLOYMENT_BUCKET set"
  ;;

add-box)
  [ -n "$ARG" ] || die "usage: fleet add-box <label> [--apply]"
  out="$HOME/secrets/carloku-fleet-$FLEET-$ARG.token"
  say "register $FLEET/$ARG; its bearer token (printed by carlos exactly once) goes to $out (0600), never this terminal"
  if [ -n "$APPLY" ]; then
    umask 077; mkdir -p "$HOME/secrets"
    [ ! -e "$out" ] || die "$out already exists — a second add-box only refuses the label; use 'carlos fleets rotate-token'"
    carlos fleets add-box --account "$ACCOUNT" "$FLEET" "$ARG" \
      | sed -n "s#^$FLEET/$ARG token: ##p" > "$out"
    [ -s "$out" ] || { rm -f "$out"; die "no token in add-box's output — check 'carlos fleets ls'"; }
    say "token saved to $out"
  else
    echo "  would run: carlos fleets add-box --account $ACCOUNT $FLEET $ARG  > token captured to $out"
  fi
  ;;

host-env)
  [ -n "$ARG" ] || die "usage: fleet host-env <label> [--dns]"
  host_env "$ARG"
  cat >&2 <<EOF

ops carloku fleet: install adds the secret lines itself, from ~/secrets:
  CARLOS_TUNNEL_TOKEN   ~/secrets/carloku-fleet-$FLEET-$ARG.token   (fleet add-box)
  CARLOS_SECRETS_KEY    $SECRETS_KEY_FILE   (fleet secrets-key)
  CARLOS_DNSIMPLE_TOKEN Bitwarden '$BW_ITEM_DNSIMPLE' — only with --dns
and /etc/carlos/credentials from $AWS_CREDS_FILE (IAM user carloku-$FLEET-…,
infra/prod/hibernate.tf): static keys for s3://$BUCKET only.
EOF
  ;;

secrets-key)
  # Every secret and credential for an app on the fleet is sealed to this
  # key's public half; the private half lives in each box's host.env and in
  # ~/secrets on the operator's machine, nowhere else.
  if [ -s "$SECRETS_KEY_FILE" ]; then
    say "secrets key already minted ($SECRETS_KEY_FILE)"
  elif [ -n "$APPLY" ]; then
    ( umask 077; mkdir -p "$HOME/secrets"; carlos secrets genkey > "$SECRETS_KEY_FILE" )
    grep -q '^CARLOS_SECRETS_KEY=.' "$SECRETS_KEY_FILE" || { rm -f "$SECRETS_KEY_FILE"; die "genkey printed no key"; }
    say "secrets key minted to $SECRETS_KEY_FILE (0600)"
  else
    echo "  would run: carlos secrets genkey > $SECRETS_KEY_FILE (0600)"
  fi
  pub="$(sed -n 's/^CARLOS_SECRETS_PUBKEY=//p' "$SECRETS_KEY_FILE" 2>/dev/null || true)"
  if [ -n "$pub" ]; then
    run carlos fleets secrets-key --account "$ACCOUNT" "$FLEET" "$pub"
  else
    echo "  would run: carlos fleets secrets-key --account $ACCOUNT $FLEET <its public half>"
  fi
  ;;

install)
  # A freshly reinstalled Debian-family box (systemd, amd64/arm64) reached as
  # a sudoer over SSH. Writes only what CARLOS's remote-host runbook asks for
  # (platform infra/remote-host.md): the binary, /etc/carlos/{credentials,
  # host.env}, then `carlos bootstrap -offcloud` and the edge unit. Secrets
  # stream over SSH stdin from ~/secrets — never argv, never this terminal.
  [ -n "$ARG" ] && [ -n "$BOX" ] || die "usage: fleet install <label> --box <ssh target> [--dns] [--open-web] [--apply]"
  token_file="$HOME/secrets/carloku-fleet-$FLEET-$ARG.token"
  for f in "$token_file" "$SECRETS_KEY_FILE" "$AWS_CREDS_FILE"; do
    [ -s "$f" ] || die "missing $f (add-box / secrets-key / the IAM key — see host-env)"
  done
  on() { ssh -o ConnectTimeout=15 "$BOX" "$@"; }
  facts="$(on 'sudo -n true && echo sudo=ok; uname -m; command -v openssl curl sha256sum systemctl | wc -l')" \
    || die "can't reach $BOX as a passwordless sudoer"
  printf '%s\n' "$facts" | grep -qx 'sudo=ok' || die "$BOX: sudo -n refused"
  case "$(printf '%s\n' "$facts" | sed -n 2p)" in
    x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) die "$BOX: unsupported arch" ;;
  esac
  [ "$(printf '%s\n' "$facts" | sed -n 3p)" = 4 ] || die "$BOX lacks one of openssl curl sha256sum systemctl"
  version="${CARLOKU_HOST_VERSION:-$(curl -fsS https://apt.carlosframework.com/latest.txt)}"
  [ -n "$version" ] || die "couldn't read the current CARLOS version"
  say "$BOX → fleet box $FLEET/$ARG: carlos $version linux-$arch, tunnel $TUNNEL_URL${WITH_DNS:+, wildcard certs}${OPEN_WEB:+, ufw opens 80/443}"
  if [ -z "$APPLY" ]; then
    echo "  would: download + signature-check carlos-linux-$arch $version → /opt/carlos/carlos"
    echo "  would: write /etc/carlos/credentials (0600) from $AWS_CREDS_FILE"
    echo "  would: write /etc/carlos/host.env (0600) — the host-env lines + tunnel token + secrets key${WITH_DNS:+ + DNSimple token}"
    [ -n "$OPEN_WEB" ] && echo "  would: ufw allow 80/tcp + 443/tcp (spaces served directly, not through the tunnel)"
    echo "  would: carlos bootstrap -offcloud; systemctl start carlos-edge; wait for 'tunnel connected'"
    exit 0
  fi
  [ -n "$WITH_DNS" ] && dnsimple_token

  say "binary"
  on "set -eu; d=\$(mktemp -d); cd \$d
    rel=https://github.com/carlosframework/releases/releases/download/$version
    curl -fsSLO \$rel/carlos-linux-$arch; curl -fsSLO \$rel/SHA256SUMS.txt; curl -fsSLO \$rel/SHA256SUMS.txt.sig
    printf '\\060\\052\\060\\005\\006\\003\\053\\145\\160\\003\\041\\000' > pub.der
    echo '$CARLOS_RELEASES_PUBKEY' | base64 -d >> pub.der
    base64 -d SHA256SUMS.txt.sig > sig.bin
    openssl pkeyutl -verify -pubin -inkey pub.der -keyform DER -rawin -in SHA256SUMS.txt -sigfile sig.bin
    sha256sum -c --ignore-missing SHA256SUMS.txt
    sudo -n install -D -m 0755 carlos-linux-$arch /opt/carlos/carlos
    cd /; rm -rf \$d; /opt/carlos/carlos version"

  say "credentials + host.env"
  on "sudo -n install -d -m 0755 /etc/carlos && sudo -n sh -c 'umask 077; cat > /etc/carlos/credentials'" < "$AWS_CREDS_FILE"
  {
    host_env "$ARG"
    printf 'CARLOS_TUNNEL_TOKEN=%s\n' "$(cat "$token_file")"
    grep '^CARLOS_SECRETS_KEY=' "$SECRETS_KEY_FILE"
    [ -n "$WITH_DNS" ] && printf 'CARLOS_DNSIMPLE_TOKEN=%s\n' "$DNSIMPLE_TOKEN"
    true
  } | on "sudo -n sh -c 'umask 077; cat > /etc/carlos/host.env'"

  if [ -n "$OPEN_WEB" ]; then
    say "firewall: 80/443"
    on "sudo -n ufw allow 80/tcp >/dev/null && sudo -n ufw allow 443/tcp >/dev/null && sudo -n ufw status | grep -E '^(80|443)/tcp '"
  fi

  say "bootstrap"
  on "sudo -n /opt/carlos/carlos bootstrap -offcloud && sudo -n systemctl start carlos-edge.service"
  say "waiting for the tunnel (up to 2 minutes)…"
  if on "for i in \$(seq 1 24); do sudo -n journalctl -u carlos-edge --since '-5min' --no-pager -o cat | grep -q 'tunnel connected' && exit 0; sleep 5; done; exit 1"; then
    say "$FLEET/$ARG connected. Confirm it on the console's fleet page (heartbeat freshness), not 'fleets ls'."
  else
    say "no 'tunnel connected' yet — last edge log lines:"
    on "sudo -n journalctl -u carlos-edge --no-pager -o cat -n 25" | grep -v -i -E 'token|secret|key=' || true
    exit 1
  fi
  ;;

blobs-on)
  # Every space on a router box writes new uploads to S3, and each one's
  # migration sweep (server: internal/messenger/blobmigrate.go) copies its pre-flip disk uploads
  # across at its next start. lchat env set --all restarts awake spaces (a
  # blip) and leaves hibernating ones to pick it up when they next wake.
  [ -n "$BOX" ] || die "usage: fleet blobs-on --box <ssh alias> [--apply]"
  say "uploads to s3://$BUCKET/$BLOB_PREFIX for every space on $BOX"
  run ssh "$BOX" "sudo -n /opt/lchat/lchat env set --all LCHAT_BLOB_S3_BUCKET=$BUCKET 'LCHAT_BLOB_S3_PREFIX=$BLOB_PREFIX' LCHAT_BLOB_S3_REGION=$REGION"
  ;;

app-env)
  # The Carloku app's default bundle: where every space's uploads go, and the
  # key to reach them (sealed to the fleet's secrets key), plus the two public
  # service URLs every space shares. Every named bundle layers on top of it.
  # Key values come from a 0600 file and go straight onto carlos's argv —
  # never printed here.
  say "app $APP: shared URLs — fetch $FETCH_URL, push relay $PUSH_RELAY_URL"
  run carlos env set --account "$ACCOUNT" --app "$APP" "LCHAT_FETCH_URL=$FETCH_URL" "LCHAT_PUSH_RELAY_URL=$PUSH_RELAY_URL"
  [ -z "$URLS_ONLY" ] || exit 0
  say "app $APP: uploads to s3://$BUCKET/$BLOB_PREFIX (key from $BLOB_KEY_FILE)"
  [ -s "$BLOB_KEY_FILE" ] || die "missing $BLOB_KEY_FILE — mint a key for IAM user eleven-app-blobs into it ([default] format, 0600)"
  run carlos env set --account "$ACCOUNT" --app "$APP" LCHAT_BLOB_S3_BUCKET="$BUCKET" "LCHAT_BLOB_S3_PREFIX=$BLOB_PREFIX" LCHAT_BLOB_S3_REGION="$REGION"
  ak="$(awk -F' *= *' '$1=="aws_access_key_id"{print $2}' "$BLOB_KEY_FILE")"
  sk="$(awk -F' *= *' '$1=="aws_secret_access_key"{print $2}' "$BLOB_KEY_FILE")"
  [ -n "$ak" ] && [ -n "$sk" ] || die "$BLOB_KEY_FILE lacks aws_access_key_id / aws_secret_access_key"
  if [ -n "$APPLY" ]; then
    carlos secrets set --account "$ACCOUNT" --app "$APP" "LCHAT_BLOB_S3_ACCESS_KEY=$ak" "LCHAT_BLOB_S3_SECRET_KEY=$sk"
  else
    echo "  would seal: LCHAT_BLOB_S3_ACCESS_KEY LCHAT_BLOB_S3_SECRET_KEY into $APP's default bundle"
  fi
  ;;

move)
  host="$ARG"
  [ -n "$host" ] && [ -n "$BOX" ] && [ -n "$TO" ] || die "usage: fleet move <host> --box <old box ssh alias> --to <fleet box IPv4> [--apply]"
  zone="$(zone_of "$host")"
  [ -n "$zone" ] || die "$host isn't in a zone on the Eleven DNSimple account ($DNSIMPLE_ZONES) — move its DNS by hand"
  [ "$zone" = "$DOMAIN" ] || die "$host is under $zone, not the app's domain $DOMAIN — an exact name moves with 'carlos domains attach', not automated here yet"
  label="${host%."$zone"}"
  case "$label" in *.*) die "$host is two labels under $zone; a CARLOS instance host is one label (carlos domains attach covers exact names)" ;; esac
  say "move $host: $BOX → fleet box $TO (zone $zone)"

  # 0. What our router knows about it, recorded before anything changes (a
  #    read-only SSH session even in a dry run — it still gets a ledger entry) —
  #    the facts a rollback needs (hibernate, canary, version).
  row="$(ssh "$BOX" "/opt/lchat/lchat instances" 2>/dev/null | awk -v h="$host" '$1==h')"
  [ -n "$row" ] || die "$BOX doesn't route $host (lchat instances) — wrong box, or already moved"
  canary="$(printf '%s\n' "$row" | awk '{print $6}')"
  if [ "$canary" != "canary" ] && [ -z "${CARLOKU_MOVE_REAL:-}" ]; then
    die "$host is a real space — drill move + rollback on a canary first, then CARLOKU_MOVE_REAL=1 (see this script's header)"
  fi
  umask 077; mkdir -p "$HOME/secrets"
  printf '%s\n' "$row" > "$HOME/secrets/carloku-move-$host.route"
  say "0/5 route recorded to ~/secrets/carloku-move-$host.route: $row"

  # 0b. Its uploads must already be in S3 — on a box disk they'd be left
  #     behind (kepler's reinstall lost five that way). Wake it so its
  #     migration sweep runs, then wait for the disk dir to empty.
  disk_blobs() { ssh "$BOX" "find /data/$host-blobs -maxdepth 1 -type f ! -name '.*' ! -name '*.part' 2>/dev/null | wc -l" | tr -d ' '; }
  left="$(disk_blobs)"
  if [ "${left:-0}" != 0 ]; then
    say "0b $left upload(s) still only on $BOX's disk — waking $host so its migration sweep moves them to S3"
    if [ -n "$APPLY" ]; then
      curl -fsS --max-time 30 -o /dev/null "https://$host/api/version" || true
      deadline=$(( $(date +%s) + 300 ))
      while [ "$(disk_blobs)" != 0 ]; do
        [ "$(date +%s)" -lt "$deadline" ] || die "uploads still on $BOX's disk after 5m — is S3 on for it (fleet blobs-on)? Nothing moved."
        printf '.'; sleep 10
      done; echo
    else
      echo "  would wake https://$host and wait for /data/$host-blobs to empty"
    fi
  else
    say "0b uploads: none left on $BOX's disk"
  fi
  # 0c. Its settings (push relay token, entitlement, admin token…) and its
  #     web-push keys, into a per-space bundle sealed to the fleet's key.
  #     Read over SSH into memory and handed to carlos — never printed, never
  #     on disk here. The app-wide upload settings stay in the default bundle.
  envname="$label"
  say "0c settings → sealed environment bundle '$envname' on $APP"
  exported="$(ssh "$BOX" "sudo -n /opt/lchat/lchat env export $host")" || die "lchat env export failed on $BOX (a build with #1653?) — nothing moved"
  adopt_disk_apps "$host" "$exported"
  pairs=()
  while IFS= read -r line; do
    case "$line" in ""|LCHAT_BLOB_S3_*|LCHAT_APPS_DIR=*) continue ;; esac
    pairs+=("$line")
  done <<<"$exported"
  unset exported
  [ "${#pairs[@]}" -gt 0 ] || die "no settings exported for $host — nothing moved"
  printf '  keys: '; for p in "${pairs[@]}"; do printf '%s ' "${p%%=*}"; done; echo
  if [ -n "$APPLY" ]; then
    carlos secrets set --account "$ACCOUNT" --app "$APP" --environment "$envname" "${pairs[@]}" >/dev/null
  else
    echo "  would seal those into environment '$envname'"
  fi
  unset pairs
  # 1. The space exists on the fleet first, so the first request after the
  #    DNS flip finds a route there.
  if carlos instances list --account "$ACCOUNT" --app "$APP" 2>/dev/null | grep -qw "$host"; then
    say "1/5 instance record $host already exists on $APP"
  else
    say "1/5 create the instance record on $APP"
    run carlos instances create --account "$ACCOUNT" --app "$APP" --host "$host" --channel edge --environment "$envname"
  fi
  # 2. Our router stops serving it and tombstones the mesh peers, so nothing
  #    on our side wakes it again; data stays in /data and in S3.
  say "2/5 stop routing it on $BOX (lchat remove --stop; DB/env kept; mesh peers tombstoned)"
  run ssh "$BOX" "sudo -n /opt/lchat/lchat remove --stop $host"
  # 3. The lease gate: never point DNS at a new writer while the old one may
  #    still hold the space.
  say "3/5 wait for the S3 lease to clear (s3://$BUCKET/$PREFIX/$host/lock.json)"
  if [ -n "$APPLY" ]; then
    deadline=$(( $(date +%s) + 1200 ))
    while lease_held "$host"; do
      [ "$(date +%s)" -lt "$deadline" ] || die "lease still held after 20m — investigate before flipping DNS (rollback: fleet rollback $host --box $BOX)"
      printf '.'; sleep 30
    done; echo
  fi
  # 4. One A record, one host: a specific record beats the wildcard, so this
  #    moves exactly this space and is reversible by deleting it again.
  say "4/5 point $host's A record at $TO (TTL 60)"
  if [ -n "$APPLY" ]; then
    dnsimple_token
    existing="$(dns GET "/zones/$zone/records?name=$label&type=A" | jq -r '.data[0].id // empty')"
    body="$(jq -nc --arg n "$label" --arg c "$TO" '{name:$n,type:"A",content:$c,ttl:60}')"
    if [ -n "$existing" ]; then dns PATCH "/zones/$zone/records/$existing" "$body" >/dev/null
    else dns POST "/zones/$zone/records" "$body" >/dev/null; fi
  else
    echo "  would upsert: $label.$zone A $TO ttl 60 (DNSimple account $DNSIMPLE_ACCOUNT)"
  fi
  # 5. Prove it: the fleet box restored the space and serves it.
  say "5/5 verify https://$host is served by CARLOS (x-carlos-version) and answers /api/version"
  if [ -n "$APPLY" ]; then
    deadline=$(( $(date +%s) + 600 ))
    until curl -fsS --max-time 15 --resolve "$host:443:$TO" -D - -o /dev/null "https://$host/api/version" 2>/dev/null | grep -qi '^x-carlos-version'; do
      [ "$(date +%s)" -lt "$deadline" ] || die "$TO isn't serving $host after 10m — rollback: fleet rollback $host --box $BOX"
      printf '.'; sleep 15
    done; echo
    say "$host is on the fleet. Undo: ./deploy/ops carloku fleet rollback $host --box $BOX --apply"
  fi
  ;;

point)
  [ -n "$ARG" ] && [ -n "$TO" ] || die "usage: fleet point <host> --to <ipv4> [--apply]"
  say "point $ARG at $TO (TTL 60)"
  if [ -n "$APPLY" ]; then upsert_a "$ARG" "$TO"; say "done"; else echo "  would upsert: $ARG A $TO"; fi
  ;;

point-wildcard)
  # *.$DOMAIN at one fleet box (Paul, 2026-11-28), so cloud needs no DNS
  # credential for new spaces. First every $DOMAIN name the old box still
  # serves (lchat instances: spaces not moved yet, tunnel.$DOMAIN, canaries)
  # gets its own A record at the box it is on today, so the flip moves
  # nothing that is still served there. Undo: point-wildcard --to <old box IP>.
  # Holds while the fleet has ONE serving box; before a second joins,
  # `fleet ingress` moves these names to the platform's edges instead.
  [ -n "$TO" ] || die "usage: fleet point-wildcard --to <fleet box IPv4> [--box <old box ssh alias>] [--apply]"
  BOX="${BOX:-elevenbox}"
  dnsimple_token
  wild="$(dns GET "/zones/$DOMAIN/records?name=%2A&type=A" | jq -r '.data[0] | "\(.id) \(.content)"')"
  wid="${wild%% *}"; from="${wild#* }"
  [ -n "$wid" ] && [ "$wid" != null ] || die "no *.$DOMAIN A record found"
  [ "$from" != "$TO" ] || { say "*.$DOMAIN already points at $TO"; exit 0; }
  say "*.$DOMAIN: $from → $TO; first, pin what $BOX still serves under $DOMAIN to $from"
  hosts="$(ssh "$BOX" "/opt/lchat/lchat instances" 2>/dev/null | awk -v d=".$DOMAIN" 'NR>1 && length($1) > length(d) && substr($1, length($1)-length(d)+1) == d {print $1}')"
  hosts="$(printf '%s\ntunnel.%s\n' "$hosts" "$DOMAIN" | grep . | sort -u)"
  for h in $hosts; do
    l="${h%."$DOMAIN"}"
    case "$l" in *.*|'*') continue ;; esac   # one label only; never the wildcard itself
    have="$(dns GET "/zones/$DOMAIN/records?name=$l&type=A" | jq -r '.data[0].content // empty')"
    if [ -n "$have" ]; then echo "  $h already has its own A record ($have)"; continue; fi
    if [ -n "$APPLY" ]; then upsert_a "$h" "$from"; echo "  pinned $h → $from"
    else echo "  would pin $h A $from (ttl 60)"; fi
  done
  if [ -n "$APPLY" ]; then
    dns PATCH "/zones/$DOMAIN/records/$wid" "$(jq -nc --arg c "$TO" '{content:$c,ttl:60}')" >/dev/null
    say "*.$DOMAIN → $TO. New spaces resolve to the fleet box; undo: fleet point-wildcard --to $from --apply"
  else
    echo "  would point *.$DOMAIN A $TO (record $wid, ttl 60)"
  fi
  echo "note: this opened an operator SSH session to $BOX — ledger why-entry: ops ledger \"…\""
  ;;

move-domain)
  # A space whose members reach it at its own name (team.elevenmessenger.com,
  # chat.paulca.com…). On Carloku an instance's host is always <label>.<app
  # domain>; the custom name is attached on top (carlos domains attach), so
  # the browser origin — and every member's per-origin keys — never change.
  # The instance host does, and the platform parks a space's database under
  # its instance host, so the replica is COPIED to the new prefix (the old
  # copy stays: until DNS flips, undo = `lchat readopt` on the old box).
  # Uploads keep their old prefix via an explicit LCHAT_BLOB_S3_PREFIX.
  # Bots are not moved: provision fresh ones after (ops carloku bots).
  host="$ARG"
  [ -n "$host" ] && [ -n "$AS" ] && [ -n "$BOX" ] && [ -n "$TO" ] || die "usage: fleet move-domain <custom host> --as <label> --box <ssh alias> --to <fleet box IPv4> [--apply]"
  case "$AS" in *[!a-z0-9-]*|-*|"") die "--as must be a lowercase label (letters, digits, hyphens)" ;; esac
  [ "${#AS}" -le 32 ] || die "--as is longer than 32 characters (Carloku environment names)"
  newhost="$AS.$DOMAIN"
  [ "$host" != "$newhost" ] || die "$host is already under $DOMAIN — use fleet move"
  zone="$(zone_of "$host")"
  say "move $host: $BOX → fleet box $TO as instance $newhost (custom name attached)"

  row="$(ssh "$BOX" "/opt/lchat/lchat instances" 2>/dev/null | awk -v h="$host" '$1==h')"
  [ -n "$row" ] || die "$BOX doesn't route $host (lchat instances) — wrong box, or already moved"
  if [ "$(printf '%s\n' "$row" | awk '{print $6}')" != canary ] && [ -z "${CARLOKU_MOVE_REAL:-}" ]; then
    die "$host is a real space — CARLOKU_MOVE_REAL=1 once you mean it"
  fi
  umask 077; mkdir -p "$HOME/secrets"
  printf '%s\n' "$row" > "$HOME/secrets/carloku-move-$host.route"
  say "0/7 route recorded to ~/secrets/carloku-move-$host.route"
  if [ -n "$(aws_ s3 ls "s3://$BUCKET/$PREFIX/$newhost/" 2>/dev/null)" ]; then
    die "s3://$BUCKET/$PREFIX/$newhost/ already holds data — pick another --as label"
  fi

  # 1. Uploads already in S3 (same gate as move).
  left="$(ssh "$BOX" "find /data/$host-blobs -maxdepth 1 -type f ! -name '.*' ! -name '*.part' 2>/dev/null | wc -l" | tr -d ' ')"
  [ "${left:-0}" = 0 ] || die "$left upload(s) still on $BOX's disk for $host — wake it so its migration sweep runs (fleet blobs-on), then retry"
  say "1/7 uploads: none left on $BOX's disk"

  # 2. Settings + push keys, sealed into the space's bundle; uploads pinned
  #    to the prefix they already live under.
  exported="$(ssh "$BOX" "sudo -n /opt/lchat/lchat env export $host")" || die "lchat env export failed on $BOX — nothing moved"
  adopt_disk_apps "$host" "$exported"
  pairs=("LCHAT_BLOB_S3_PREFIX=blobs/$host")
  while IFS= read -r line; do
    case "$line" in ""|LCHAT_BLOB_S3_*|LCHAT_APPS_DIR=*) continue ;; esac
    pairs+=("$line")
  done <<<"$exported"
  unset exported
  printf '  keys: '; for p in "${pairs[@]}"; do printf '%s ' "${p%%=*}"; done; echo
  if [ -n "$APPLY" ]; then
    carlos secrets set --account "$ACCOUNT" --app "$APP" --environment "$AS" "${pairs[@]}" >/dev/null
    say "2/7 settings sealed into environment '$AS'"
  else
    echo "  would seal those into environment '$AS'"
  fi
  unset pairs

  # 3. The old box lets go: final checkpoint, lease released.
  say "3/7 stop routing it on $BOX, wait for the S3 lease to clear"
  run ssh "$BOX" "sudo -n /opt/lchat/lchat remove --stop $host"
  if [ -n "$APPLY" ]; then
    deadline=$(( $(date +%s) + 1200 ))
    while lease_held "$host"; do
      [ "$(date +%s)" -lt "$deadline" ] || die "lease still held after 20m — nothing copied; undo: ssh $BOX sudo -n /opt/lchat/lchat readopt $host …"
      printf '.'; sleep 30
    done; echo
  fi

  # 4. The parked database, copied under the instance host the platform will
  #    restore from. Never the lease file.
  say "4/7 copy s3://$BUCKET/$PREFIX/$host/ → $PREFIX/$newhost/"
  if [ -n "$APPLY" ]; then
    aws_ s3 sync "s3://$BUCKET/$PREFIX/$host/" "s3://$BUCKET/$PREFIX/$newhost/" --exclude lock.json --only-show-errors \
      || die "replica copy failed — DNS untouched; undo: readopt $host on $BOX"
  fi

  # 5. The instance, bound to its bundle, and the custom name on top.
  say "5/7 create $newhost, attach $host"
  run carlos instances create --account "$ACCOUNT" --app "$APP" --host "$newhost" --channel edge --environment "$AS"
  if [ -n "$APPLY" ]; then
    out="$(carlos domains attach --account "$ACCOUNT" --app "$APP" --route "$newhost" "$host" 2>&1)" || { printf '%s\n' "$out" >&2; die "domains attach failed — DNS untouched; undo: readopt $host on $BOX"; }
    printf '%s\n' "$out" | sed 's/^/  /'
    # The console prints "Add:  TXT <name> -> <value>" when it wants proof.
    proof="$(printf '%s\n' "$out" | sed -n 's/^Add:  TXT \([^ ]*\) -> \(.*\)$/\1 \2/p' | head -1)"
    if [ -n "$proof" ]; then
      pname="${proof%% *}"; txt="${proof#* }"; pname="${pname%.}"
      if [ -n "$txt" ]; then
        dns_record TXT "$pname" "$txt"
        sleep 30
        carlos domains verify --account "$ACCOUNT" --app "$APP" "$host" || die "domain proof not accepted yet — rerun: carlos domains verify --app $APP $host"
      else
        die "add the TXT record above in $host's own DNS, run: carlos domains verify --app $APP $host — then point $host at $TO"
      fi
    fi
  else
    echo "  would run: carlos domains attach --app $APP --route $newhost $host (proving it by TXT if asked)"
  fi

  # 6. DNS: the custom name to the fleet box.
  # The instance's own name too: the bots sidecar reaches its space there
  # (internal/bot/sidecar_carlos.go), and under the *.$DOMAIN wildcard it would otherwise
  # resolve to the old box.
  say "6/7 point $host (and $newhost) at $TO"
  if [ -n "$APPLY" ]; then upsert_a "$newhost" "$TO"; else echo "  would upsert: $newhost A $TO ttl 60"; fi
  if [ -n "$APPLY" ]; then
    upsert_a "$host" "$TO"
  else
    echo "  would upsert: $host A $TO ttl 60$([ -z "$zone" ] && echo " (personal DNSimple context '$PERSONAL_DNS_CONTEXT')")"
  fi

  # 7. Served by the platform at the custom name (its certificate is minted
  #    on the first request after the name points here — allow a few minutes).
  say "7/7 verify https://$host is served by CARLOS"
  if [ -n "$APPLY" ]; then
    deadline=$(( $(date +%s) + 900 ))
    until curl -fsS --max-time 15 --resolve "$host:443:$TO" -D - -o /dev/null "https://$host/api/version" 2>/dev/null | grep -qi '^x-carlos-version'; do
      [ "$(date +%s)" -lt "$deadline" ] || die "$TO isn't serving $host after 15m — check carlos domains list --app $APP"
      printf '.'; sleep 20
    done; echo
    say "$host is on the fleet as $newhost. Bots: provision fresh ones (ops carloku bots), then remove the old bot accounts."
  fi
  ;;

rollback)
  host="$ARG"
  [ -n "$host" ] && [ -n "$BOX" ] || die "usage: fleet rollback <host> --box <old box ssh alias> [--apply]"
  zone="$(zone_of "$host")"
  [ -n "$zone" ] || die "$host isn't in a zone on the Eleven DNSimple account — revert its DNS by hand"
  label="${host%."$zone"}"
  facts="$HOME/secrets/carloku-move-$host.route"
  [ -s "$facts" ] || die "no recorded route for $host ($facts) — move records it before removing; without it, pass the facts to lchat readopt by hand"
  row="$(cat "$facts")"
  # The columns `lchat instances` prints: host kind status version hibernate canary replication socket.
  flags=""
  [ "$(printf '%s' "$row" | awk '{print $5}')" = "yes" ] && flags="$flags --hibernate"
  [ "$(printf '%s' "$row" | awk '{print $6}')" = "canary" ] && flags="$flags --canary"
  repl="$(printf '%s' "$row" | awk '{print $7}')"
  case "$repl" in stream|batched|daily) flags="$flags --replication $repl" ;; esac
  say "roll $host back onto $BOX (recorded: $row)"
  # Order matters (learned on the 2026-11-07 drill): every step that can fail
  # runs before DNS moves, so a half-done rollback leaves the space where it
  # was, still serving. The SSH preflight catches a locked agent up front.
  ssh -o ConnectTimeout=15 "$BOX" true || die "can't reach $BOX over SSH (agent unlocked?) — nothing changed"
  # 1. The route back on our router, from the kept env — losslessly. It can't
  #    wake the space yet: the fleet box still holds the lease, so a stray
  #    request here 503s rather than splitting the writer.
  say "1/4 lchat readopt on $BOX:$flags"
  run ssh "$BOX" "sudo -n /opt/lchat/lchat readopt $host$flags"
  # 2. The Carloku record goes, so the fleet box retires the route, checkpoints
  #    and releases the lease (seconds, on the drill).
  say "2/4 delete the instance record on $APP"
  run carlos instances delete --account "$ACCOUNT" --app "$APP" --host "$host"
  # 3. The same lease gate as move, in reverse.
  say "3/4 wait for the fleet box to release the S3 lease"
  if [ -n "$APPLY" ]; then
    deadline=$(( $(date +%s) + 1200 ))
    while lease_held "$host"; do
      [ "$(date +%s)" -lt "$deadline" ] || die "lease still held after 20m — DNS left on the fleet box; investigate"
      printf '.'; sleep 15
    done; echo
  fi
  # 4. DNS last: requests move only once our router can actually serve them.
  say "4/4 delete $host's A record (the *.$zone wildcard takes it back to $BOX)"
  if [ -n "$APPLY" ]; then
    dnsimple_token
    rec="$(dns GET "/zones/$zone/records?name=$label&type=A" | jq -r '.data[0].id // empty')"
    if [ -n "$rec" ]; then dns DELETE "/zones/$zone/records/$rec" >/dev/null; else say "  no specific A record — nothing to delete"; fi
    say "$host is back on $BOX"
  else
    echo "  would delete: $label.$zone A (DNSimple account $DNSIMPLE_ACCOUNT)"
  fi
  ;;

*) usage ;;
esac
