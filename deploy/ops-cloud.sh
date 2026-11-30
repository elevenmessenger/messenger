#!/usr/bin/env sh
# 🤖 ops cloud — the cloud provisioner's operator verbs.
#
#   ./deploy/ops cloud carloku status       # read-only: plan push / create on? paused?
#   ./deploy/ops cloud carloku configure    # OWN TERMINAL ONLY (Bitwarden + carlos)
#                     [--rotate]            #  re-mint the credential
#   ./deploy/ops cloud carloku configure --provision [--rotate]   # OWN TERMINAL
#                     # creates on Carloku: the cloud-provision credential +
#                     # the push relay admin token; creation left PAUSED
#   ./deploy/ops cloud carloku configure --provision --off        # OWN TERMINAL
#                     # rollback: creates go back to controld
#   ./deploy/ops cloud carloku creation pause|resume [--apply]   # OWN TERMINAL
#   ./deploy/ops cloud carloku drill        # OWN TERMINAL: one real create + its reap, timed
#   ./deploy/ops cloud carloku push-backfill [label…] [--apply]
#                     # no labels: read-only list of bundles lacking a push token;
#                     # labels + --apply (OWN TERMINAL): mint one each and seal it
#
# Creating on Carloku (docs/cloud-on-carloku.md § Create and delete): with
# LCHAT_CARLOKU_PROVISION_TOKEN (a second credential, "cloud-provision", role
# `instance`, app `eleven`) cloud creates and deletes spaces on Carloku
# instead of controld. Stopping controld then no longer pauses creation, so
# the pause is cloud's own LCHAT_CLOUD_CREATION_PAUSED=1 line, which
# configure --provision adds and `creation resume` removes. The drill proves
# the path while creation is paused: one real create (the id is spent) and
# its reap, through cloud's admin API.
#
# carloku: cloud writes each moved space's plan (entitlement, storage cap,
# paid seats) into its Carloku settings bundle (docs/cloud-on-carloku.md,
# cloud_carloku.go). It's switched on by one env line in /data/cloud.env,
# LCHAT_CARLOKU_TOKEN: a Carloku service credential, role `operate`, bound to
# app `eleven`, named "cloud-plan-push".
#
# What this encodes that prose would otherwise carry:
#   - The credential is minted with YOUR carlos login (`carlos services
#     create … --json`), into a shell variable. Its secret prints exactly once
#     and is never echoed, put on a command line, or written to disk here.
#   - The complete copy of /data/cloud.env is the Bitwarden "cloud.env" note
#     (deploy/vault-items.sh). lchat-env-install REPLACES the file, so the
#     line is MERGED into the note, the note is written FIRST, and the box is
#     installed from what the vault then returns: box == vault, always.
#   - A note without cloud's own LCHAT_ADMIN_TOKEN and LCHAT_CLOUD_BASE_DOMAIN
#     lines isn't cloud's env (or is a truncated copy): refused.
#   - Never half-applied: if cloud doesn't come back up logging "carloku plan
#     push on", the note and the box go back to the previous content and the
#     just-minted credential is revoked.
#   - Idempotent: an env that already has the line, with cloud logging it on,
#     is left alone unless --rotate (which rotates the same credential).
#   - configure refuses to run inside an agent shell (CLAUDECODE) or without a
#     terminal: the unlock and the secret belong in the operator's terminal.
#
# 🤖 Once cloud itself runs on Carloku (`ops carloku service cutover cloud`),
# the box verbs here would edit a copy that no longer serves: `creation`
# hands over to `ops creation` (which flips the app's bundle), `configure`
# refuses (the bundle is written from the note by `ops carloku service env
# cloud`), and `status` says where cloud is. `drill` and `push-backfill`
# only talk to the public name and Carloku, so they work either way.
#
# Box SSH sessions incur a why-entry in the public access ledger:
# `ops ledger "…"` drafts it.
set -eu
here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
CLOUD_BOX="${LCHAT_CLOUD_BOX:-elevenbox}"
CARLOS="${CARLOS:-carlos}"
CRED_NAME="cloud-plan-push"
ACCOUNT="${LCHAT_CARLOKU_ACCOUNT:-eleven}"
APP="${LCHAT_CARLOKU_APP:-eleven}"
KEY=LCHAT_CARLOKU_TOKEN

say() { printf '%s\n' "$*" >&2; }
die() { say "ops cloud: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'EOF'
usage: ops cloud carloku status
       ops cloud carloku configure [--rotate]   (own terminal only)
       ops cloud carloku configure --provision [--rotate|--off]   (own terminal)
       ops cloud carloku creation pause|resume [--apply]          (own terminal)
       ops cloud carloku drill                                    (own terminal)
       ops cloud carloku push-backfill [label…] [--apply]

  status     whether the running cloud logged the plan push on (no secrets
             read; one SSH session to the box).
  configure  mint the "cloud-plan-push" Carloku credential (operate, app
             eleven) with your carlos login, merge it into the "cloud.env"
             vault note, install it on the box, restart lchat-cloud, confirm.
             --rotate re-mints the secret of the existing credential.
             --provision: the same for "cloud-provision" (instance, app
             eleven), plus the push relay's admin token from the "push.env"
             note; creation is left paused. --off takes it back out.
  creation   pause or resume creation on the Carloku path (the
             LCHAT_CLOUD_CREATION_PAUSED line). Dry run until --apply.
  drill      one real create past the pause and its reap, timed.
  push-backfill
             mint a push relay token per moved space and seal it into its
             bundle (each one restarts that space once).
EOF
  exit 2
}

area="${1:-}"; [ $# -gt 0 ] && shift
cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$area" = carloku ] || usage
rotate=no provision=no off=no apply=no labels="" sub=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) rotate=yes ;;
    --provision) provision=yes ;;
    --off) off=yes ;;
    --apply) apply=yes ;;
    -h|--help) usage ;;
    -*) say "ops cloud: unknown argument $1"; usage ;;
    *) if [ "$cmd" = creation ] && [ -z "$sub" ]; then sub="$1"; else labels="$labels $1"; fi ;;
  esac
  shift
done
PROV_NAME="cloud-provision"
PROV_KEY=LCHAT_CARLOKU_PROVISION_TOKEN
RELAY_KEY=LCHAT_PUSH_RELAY_ADMIN_TOKEN
PAUSE_KEY=LCHAT_CLOUD_CREATION_PAUSED
CLOUD_URL="${LCHAT_CLOUD_PUBLIC_URL:-https://cloud.elevenmessenger.com}"
RELAY_URL="${LCHAT_PUSH_RELAY_PUBLIC_URL:-https://push.elevenmessenger.com}"
SPACE_DOMAIN="${LCHAT_CLOUD_SPACE_DOMAIN:-11ch.at}"

on_box() { ssh -o ConnectTimeout=10 -o BatchMode=yes "$CLOUD_BOX" "$@"; }

# on_carloku: the public name is served by Carloku (the edge's header), i.e.
# cloud has moved off $CLOUD_BOX.
on_carloku() { curl -fsS --max-time 15 -D - -o /dev/null "$CLOUD_URL/healthz" 2>/dev/null | grep -qi '^x-carlos-version'; }
moved_die() {
  die "cloud runs on Carloku now (eleven-cloud), not $CLOUD_BOX — $1"
}

# The running cloud's own word: its CURRENT process's journal (scoped to the
# unit's invocation id), so a line from a run before a restart never counts.
cloud_says_on() { cloud_says "carloku plan push on"; }

# cloud_says <fixed text>: did this boot of lchat-cloud log it? (The lines it
# reads are cloud.go's startup log lines; none carries a secret.)
cloud_says() {
  on_box "id=\$(systemctl show -p InvocationID --value lchat-cloud); [ -n \"\$id\" ] && journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID=\"\$id\" 2>/dev/null | grep -cF '$1'" 2>/dev/null \
    | awk '{ exit !($1 > 0) }'
}

own_terminal_or_die() {
  if [ -n "${CLAUDECODE:-}" ]; then
    die "this verb runs in your own terminal only — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
  fi
  if [ ! -t 0 ] || [ ! -t 2 ]; then
    die "configure needs a terminal (Bitwarden unlock) — run it in your own terminal."
  fi
}

bw_ready_or_die() {
  need bw "brew install bitwarden-cli"
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked) BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"; export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  bw_run 60 sync >/dev/null 2>&1 || say "  (bw sync failed — continuing on the local cache)"
}

note_id() {
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null \
    | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  case "$n" in
    1) printf '%s\n' "$ids" ;;
    0) die "no Bitwarden item named exactly '$1' (vault contract: deploy/vault-items.sh)" ;;
    *) die "$n Bitwarden items are named '$1' — trash the stale copy first (an ambiguous fetch once installed an empty cloud.env)" ;;
  esac
}
note_text() { bw_run 30 get item "$1" 2>/dev/null | jq -r '.notes // ""'; }
write_note() {  # write_note <id> <text>
  bw_run 30 get item "$1" | OPS_NOTES="$2" jq '.notes = env.OPS_NOTES' | bw encode | bw_run_stdin 60 edit item "$1" >/dev/null
}

# ---- shared by the --provision, creation and drill verbs ----------------------

env_without() { printf '%s\n' "$1" | grep -v -E "^$2=" || true; }   # <env> <KEY>
env_has() { printf '%s\n' "$1" | grep -Eq "^$2=.+"; }               # <env> <KEY>

# load_cloud_env: the "cloud.env" note into $cid / $old_env, refusing a note
# that isn't cloud's (the same check configure makes).
load_cloud_env() {
  cid="$(note_id "$BW_ITEM_CLOUD_ENV")"
  old_env="$(note_text "$cid")"
  env_has "$old_env" LCHAT_ADMIN_TOKEN && env_has "$old_env" LCHAT_CLOUD_BASE_DOMAIN \
    || die "the '$BW_ITEM_CLOUD_ENV' note lacks cloud's LCHAT_ADMIN_TOKEN / LCHAT_CLOUD_BASE_DOMAIN lines — refusing to install from it"
}

# confirmed <want>: cloud's log shows <want>, or with a leading "!" shows it
# is up ("cloud: provisioning") WITHOUT <want>.
confirmed() {
  case "$1" in
    !*) cloud_says "cloud: provisioning" && ! cloud_says "${1#!}" ;;
    *) cloud_says "$1" ;;
  esac
}

# apply_env <new env> <want>: vault first, then the box from what the vault
# returns, restart, confirm within 30s. Any failure restores the note and the
# box to $old_env, runs $after_rollback (if set), and exits 1.
apply_env() {
  restore() {
    say "ops cloud: $1 — rolling back"
    if [ "${box_touched:-no}" = yes ]; then
      printf '%s\n' "$old_env" | on_box sudo -n /usr/local/sbin/lchat-env-install cloud >/dev/null \
        && on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-cloud \
        && say "  box env restored, lchat-cloud restarted" || say "  COULD NOT restore /data/cloud.env — reinstall it from the vault note"
    fi
    if [ "${note_written:-no}" = yes ]; then
      write_note "$cid" "$old_env" && say "  vault note restored" \
        || say "  COULD NOT restore the '$BW_ITEM_CLOUD_ENV' note — restore its previous content by hand"
    fi
    [ -n "${after_rollback:-}" ] && eval "$after_rollback"
    exit 1
  }
  write_note "$cid" "$1" || restore "writing the '$BW_ITEM_CLOUD_ENV' note failed"
  note_written=yes
  installed="$(note_text "$cid")"
  [ "$installed" = "$1" ] || restore "the vault note didn't read back as written"
  box_touched=yes
  printf '%s\n' "$installed" | on_box sudo -n /usr/local/sbin/lchat-env-install cloud >/dev/null \
    || restore "installing /data/cloud.env failed"
  on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-cloud || restore "restarting lchat-cloud failed"
  echo "  lchat-cloud restarted — waiting for it to confirm"
  i=0
  while [ $i -lt 10 ]; do
    i=$((i + 1)); sleep 3
    confirmed "$2" && return 0
  done
  restore "cloud didn't confirm ($2) within 30s"
}

# api <method> <url> <bearer> [json body]: one authenticated call; the token
# reaches curl on stdin (-K -), never argv. Prints the body, then the status
# on a last line of its own.
api() {
  printf 'header = "Authorization: Bearer %s"\n' "$3" \
    | curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${4:+--data "$4"} -w '\n%{http_code}' "$2"
}

configure_provision() {
  on_carloku && moved_die "its credentials live in the app's bundle: add the line to the '$BW_ITEM_CLOUD_ENV' note, then ops carloku service env cloud --apply"
  own_terminal_or_die
  need jq; need ssh; need curl; need "$CARLOS" "the carlos CLI, logged in to console.carloku.com"
  bw_ready_or_die
  load_cloud_env
  if [ "$off" = yes ]; then
    env_has "$old_env" "$PROV_KEY" || { echo "ops cloud: the Carloku create path is already off"; exit 0; }
    new_env="$(env_without "$(env_without "$old_env" "$PROV_KEY")" "$RELAY_KEY")"
    apply_env "$new_env" "!carloku create on"
    "$CARLOS" services revoke --account "$ACCOUNT" "$PROV_NAME" </dev/null >/dev/null 2>&1 \
      && echo "  revoked '$PROV_NAME'" || say "  could NOT revoke '$PROV_NAME' — revoke it with carlos services revoke"
    echo "ops cloud: Carloku create OFF — creates and deletes go to controld again (creation pause unchanged: ops creation status)"
    exit 0
  fi
  env_has "$old_env" "$KEY" || die "no $KEY in cloud's env: run 'ops cloud carloku configure' (the plan push) first — the create path writes bundles with it"
  if env_has "$old_env" "$PROV_KEY" && [ "$rotate" = no ] && cloud_says "carloku create on"; then
    echo "ops cloud: Carloku create already on — nothing to do (--rotate to re-mint)"
    exit 0
  fi
  # The relay's admin token, from the push service's own note: cloud mints a
  # push token per new space with it (Paul, 2026-11-28).
  pid="$(note_id "$BW_ITEM_PUSH_ENV")"
  relay_admin="$(note_text "$pid" | sed -n 's/^LCHAT_ADMIN_TOKEN=//p' | head -n 1)"
  [ -n "$relay_admin" ] || die "the '$BW_ITEM_PUSH_ENV' note has no LCHAT_ADMIN_TOKEN line"
  if [ "$rotate" = yes ]; then
    out="$("$CARLOS" services rotate --account "$ACCOUNT" --json "$PROV_NAME" </dev/null)" || die "rotating '$PROV_NAME' failed"
  else
    out="$("$CARLOS" services create --role instance --app "$APP" --account "$ACCOUNT" --json "$PROV_NAME" </dev/null)" \
      || die "minting '$PROV_NAME' failed (if it already exists: --rotate)"
    after_rollback='"$CARLOS" services revoke --account "$ACCOUNT" "$PROV_NAME" </dev/null >/dev/null 2>&1 && say "  revoked $PROV_NAME" || say "  could NOT revoke $PROV_NAME"'
  fi
  secret="$(printf '%s' "$out" | jq -r '.secret // empty')"
  [ -n "$secret" ] || die "carlos's answer had no secret"
  say "  credential '$PROV_NAME' ready (instance, app $APP)"
  new_env="$(env_without "$(env_without "$old_env" "$PROV_KEY")" "$RELAY_KEY")"
  new_env="$(printf '%s\n%s=%s\n%s=%s' "$new_env" "$PROV_KEY" "$secret" "$RELAY_KEY" "$relay_admin")"
  if ! env_has "$old_env" "$PAUSE_KEY"; then
    new_env="$(printf '%s\n%s=1' "$new_env" "$PAUSE_KEY")"
    echo "  creation stays paused on the new path ($PAUSE_KEY=1)"
  fi
  unset secret relay_admin out
  apply_env "$new_env" "carloku create on"
  echo "ops cloud: Carloku create ON (creation paused). Next: ops cloud carloku drill"
  echo "note: this opened an operator SSH session — ledger why-entry: ops ledger \"…\""
}

creation_switch() {
  case "$sub" in pause|resume) ;; *) usage ;; esac
  if on_carloku; then
    say "ops cloud: cloud runs on Carloku — the switch is its bundle: ops creation $sub"
    if [ "$apply" = yes ]; then exec "$here/ops-creation.sh" "$sub" --apply; else exec "$here/ops-creation.sh" "$sub"; fi
  fi
  if [ "$apply" = no ]; then
    if [ "$sub" = pause ]; then echo "  would add $PAUSE_KEY=1 to cloud's env (vault note first), restart lchat-cloud, confirm 'creation PAUSED'"
    else echo "  would remove $PAUSE_KEY from cloud's env (vault note first), restart lchat-cloud, confirm it no longer logs 'creation PAUSED'"; fi
    echo "  (dry run — add --apply; own terminal)"
    exit 0
  fi
  own_terminal_or_die
  need jq; need ssh
  bw_ready_or_die
  load_cloud_env
  if [ "$sub" = pause ]; then
    env_has "$old_env" "$PAUSE_KEY" && { echo "ops cloud: creation already paused"; exit 0; }
    apply_env "$(printf '%s\n%s=1' "$old_env" "$PAUSE_KEY")" "creation PAUSED"
    echo "ops cloud: creation PAUSED on the Carloku path"
  else
    env_has "$old_env" "$PAUSE_KEY" || { echo "ops cloud: creation already open"; exit 0; }
    apply_env "$(env_without "$old_env" "$PAUSE_KEY")" "!creation PAUSED"
    echo "ops cloud: creation OPEN — members' creates go to Carloku"
  fi
}

drill() {
  own_terminal_or_die
  need jq; need curl
  bw_ready_or_die
  load_cloud_env
  admin="$(printf '%s\n' "$old_env" | sed -n 's/^LCHAT_ADMIN_TOKEN=//p' | head -n 1)"
  echo "ops cloud: drill — one real create past the pause (its id is spent), then its reap"
  out="$(api POST "$CLOUD_URL/api/admin/drill/create" "$admin")" || die "cloud unreachable"
  code="$(printf '%s\n' "$out" | tail -n 1)"; body="$(printf '%s\n' "$out" | sed '$d')"
  [ "$code" = 201 ] || die "drill create: HTTP $code $(printf '%s' "$body" | jq -c 'del(.setup_link)' 2>/dev/null || true)"
  host="$(printf '%s' "$body" | jq -r .host)"
  secs="$(printf '%s' "$body" | jq -r .seconds)"
  echo "  created https://$host in ${secs}s (setup link minted: $(printf '%s' "$body" | jq -r .setup_link_minted))"
  if awk -v s="$secs" 'BEGIN { exit !(s > 30) }'; then
    echo "  NOTE: create-to-ready over 30s. The synchronous create stays (Paul, 2026-11-28) — report the figure."
  fi
  curl -fsS --max-time 15 -D - -o /dev/null "https://$host/api/version" | grep -qi '^x-carlos-version' \
    && echo "  https://$host is served by Carloku" || die "https://$host isn't served by Carloku (x-carlos-version) — check DNS"
  echo "  reaping it (waits for its first stats report, up to 5 minutes)"
  i=0
  while [ $i -lt 15 ]; do
    i=$((i + 1))
    out="$(api POST "$CLOUD_URL/api/admin/drill/reap" "$admin" "{\"host\":\"$host\"}")" || die "cloud unreachable"
    code="$(printf '%s\n' "$out" | tail -n 1)"
    case "$code" in
      200) echo "ops cloud: drill passed — $host created in ${secs}s and reaped"; exit 0 ;;
      409) printf '.'; sleep 20 ;;
      *) die "drill reap: HTTP $code $(printf '%s\n' "$out" | sed '$d')" ;;
    esac
  done
  die "$host never reported within 5 minutes — it is still up; rerun the reap: ops cloud carloku drill is safe to repeat"
}

push_backfill() {
  need jq; need "$CARLOS" "the carlos CLI, logged in to console.carloku.com"
  has_token() { "$CARLOS" secrets list --account "$ACCOUNT" --app "$APP" --environment "$1" </dev/null 2>/dev/null | grep -q LCHAT_PUSH_RELAY_TOKEN; }
  if [ -z "$labels" ]; then
    echo "ops cloud: bundles on $APP and whether each has a push relay token (read-only):"
    "$CARLOS" env environments --account "$ACCOUNT" --app "$APP" </dev/null 2>/dev/null | grep -E '^[a-z0-9-]+$' | while read -r l; do
      if has_token "$l"; then echo "  $l  has one"; else echo "  $l  MISSING"; fi
    done
    echo "then: ops cloud carloku push-backfill <label…> --apply   (own terminal; each restarts that space once)"
    exit 0
  fi
  if [ "$apply" = no ]; then
    for l in $labels; do echo "  would mint a relay token labelled $l.$SPACE_DOMAIN and seal it into bundle '$l' as LCHAT_PUSH_RELAY_TOKEN"; done
    echo "  (dry run — add --apply; own terminal)"
    exit 0
  fi
  own_terminal_or_die
  need curl
  bw_ready_or_die
  pid="$(note_id "$BW_ITEM_PUSH_ENV")"
  relay_admin="$(note_text "$pid" | sed -n 's/^LCHAT_ADMIN_TOKEN=//p' | head -n 1)"
  [ -n "$relay_admin" ] || die "the '$BW_ITEM_PUSH_ENV' note has no LCHAT_ADMIN_TOKEN line"
  for l in $labels; do
    case "$l" in *[!a-z0-9-]*) die "'$l' isn't a bundle label" ;; esac
    if has_token "$l"; then echo "  $l: already has one — skipped"; continue; fi
    out="$(api POST "$RELAY_URL/api/admin/tokens" "$relay_admin" "{\"label\":\"$l.$SPACE_DOMAIN\"}")" || die "push relay unreachable"
    [ "$(printf '%s\n' "$out" | tail -n 1)" = 200 ] || die "minting a relay token for $l failed"
    tid="$(printf '%s\n' "$out" | sed '$d' | jq -r .id)"
    if printf '%s\n' "$out" | sed '$d' | jq -j .token \
        | "$CARLOS" secrets set --account "$ACCOUNT" --app "$APP" --environment "$l" LCHAT_PUSH_RELAY_TOKEN - >/dev/null; then
      echo "  $l: push relay token sealed (relay token id $tid) — the space restarts once"
    else
      api DELETE "$RELAY_URL/api/admin/tokens/$tid" "$relay_admin" >/dev/null || true
      die "sealing into '$l' failed — the minted relay token was revoked"
    fi
  done
  unset relay_admin out
  echo "ops cloud: push-backfill done. Spaces also need LCHAT_PUSH_RELAY_URL: ops carloku fleet app-env --urls --apply"
}

case "$cmd" in
status)
  need jq
  if on_carloku; then
    echo "cloud: $CLOUD_URL is served by Carloku (app eleven-cloud) — $CLOUD_BOX's copy is the rollback"
    echo "  its settings: carlos env list / secrets list --account $ACCOUNT --app eleven-cloud --environment cloud; pause: ops creation status"
    exit 0
  fi
  if cloud_says_on; then echo "cloud ($CLOUD_BOX): carloku plan push ON (this boot's log)"
  else echo "cloud ($CLOUD_BOX): carloku plan push OFF — ./deploy/ops cloud carloku configure (own terminal)"; fi
  if cloud_says "carloku create on"; then echo "cloud ($CLOUD_BOX): carloku create ON — spaces are created and deleted on Carloku"
  else echo "cloud ($CLOUD_BOX): carloku create OFF — creates go to controld (configure --provision to switch)"; fi
  if cloud_says "creation PAUSED"; then echo "cloud ($CLOUD_BOX): creation PAUSED by cloud's env (ops creation resume)"; fi
  echo "note: this opened an operator SSH session — ledger why-entry: ops ledger \"…\""
  ;;

creation) creation_switch ;;
drill) drill ;;
push-backfill) push_backfill ;;

configure)
  [ "$provision" = yes ] && { configure_provision; exit 0; }
  [ "$off" = no ] || die "--off goes with --provision"
  on_carloku && moved_die "its credentials live in the app's bundle: add the line to the '$BW_ITEM_CLOUD_ENV' note, then ops carloku service env cloud --apply"
  own_terminal_or_die
  need jq; need ssh; need "$CARLOS" "the carlos CLI, logged in to console.carloku.com"
  bw_ready_or_die
  cid="$(note_id "$BW_ITEM_CLOUD_ENV")"
  old_env="$(note_text "$cid")"
  printf '%s\n' "$old_env" | grep -Eq '^LCHAT_ADMIN_TOKEN=.+' && printf '%s\n' "$old_env" | grep -Eq '^LCHAT_CLOUD_BASE_DOMAIN=.+' \
    || die "the '$BW_ITEM_CLOUD_ENV' note lacks cloud's LCHAT_ADMIN_TOKEN / LCHAT_CLOUD_BASE_DOMAIN lines — refusing to install from it"
  has_line=no
  printf '%s\n' "$old_env" | grep -Eq "^$KEY=.+" && has_line=yes
  if [ "$has_line" = yes ] && [ "$rotate" = no ] && cloud_says_on; then
    echo "ops cloud: already configured and on — nothing to do (--rotate to re-mint)"
    exit 0
  fi

  # 1. Mint (or rotate) the credential; the secret lives only in this shell.
  if [ "$rotate" = yes ]; then
    out="$("$CARLOS" services rotate --account "$ACCOUNT" --json "$CRED_NAME" </dev/null)" || die "rotating '$CRED_NAME' failed"
    minted=no
  else
    out="$("$CARLOS" services create --role operate --app "$APP" --account "$ACCOUNT" --json "$CRED_NAME" </dev/null)" \
      || die "minting '$CRED_NAME' failed (if it already exists: --rotate)"
    minted=yes
  fi
  secret="$(printf '%s' "$out" | jq -r '.secret // empty')"
  [ -n "$secret" ] || die "carlos's answer had no secret"
  say "  credential '$CRED_NAME' ready (operate, app $APP)"

  rollback() {
    say "ops cloud: $1 — rolling back"
    if [ "${box_touched:-no}" = yes ]; then
      printf '%s\n' "$old_env" | on_box sudo -n /usr/local/sbin/lchat-env-install cloud >/dev/null \
        && on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-cloud \
        && say "  box env restored, lchat-cloud restarted" || say "  COULD NOT restore /data/cloud.env — reinstall it from the vault note"
    fi
    if [ "${note_written:-no}" = yes ]; then
      write_note "$cid" "$old_env" && say "  vault note restored" \
        || say "  COULD NOT restore the '$BW_ITEM_CLOUD_ENV' note — restore its previous content by hand"
    fi
    if [ "$minted" = no ]; then
      say "  NOTE: --rotate already retired the old secret — the restored env holds a dead token; re-run configure --rotate"
    fi
    if [ "$minted" = yes ]; then
      "$CARLOS" services revoke --account "$ACCOUNT" "$CRED_NAME" </dev/null >/dev/null 2>&1 \
        && say "  revoked '$CRED_NAME'" || say "  could NOT revoke '$CRED_NAME' — revoke it with carlos services revoke"
    fi
    exit 1
  }

  # 2. Vault first, then the box from what the vault returns.
  new_env="$( { printf '%s\n' "$old_env" | grep -v -E "^$KEY=" || true; printf '%s=%s\n' "$KEY" "$secret"; } )"
  write_note "$cid" "$new_env" || rollback "writing the '$BW_ITEM_CLOUD_ENV' note failed"
  note_written=yes
  echo "  vault note '$BW_ITEM_CLOUD_ENV' updated"
  installed="$(note_text "$cid")"
  [ "$installed" = "$new_env" ] || rollback "the vault note didn't read back as written"
  box_touched=yes
  printf '%s\n' "$installed" | on_box sudo -n /usr/local/sbin/lchat-env-install cloud >/dev/null \
    || rollback "installing /data/cloud.env failed"
  on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-cloud || rollback "restarting lchat-cloud failed"
  echo "  lchat-cloud restarted — waiting for it to log the plan push on"

  # 3. Confirm.
  i=0
  while [ $i -lt 10 ]; do
    i=$((i + 1)); sleep 3
    if cloud_says_on; then
      echo "ops cloud: carloku plan push ON — moved spaces get their plan at the next 6-hourly sweep (or plan change)"
      echo "note: this opened an operator SSH session — ledger why-entry: ops ledger \"…\""
      exit 0
    fi
  done
  rollback "cloud didn't log the plan push on within 30s"
  ;;

*) usage ;;
esac
