#!/usr/bin/env sh
# 🤖 ops cloud — the cloud provisioner's operator verbs.
#
#   ./deploy/ops cloud carloku status       # read-only: is the plan push on?
#   ./deploy/ops cloud carloku configure    # OWN TERMINAL ONLY (Bitwarden + carlos)
#                     [--rotate]            #  re-mint the credential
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

  status     whether the running cloud logged the plan push on (no secrets
             read; one SSH session to the box).
  configure  mint the "cloud-plan-push" Carloku credential (operate, app
             eleven) with your carlos login, merge it into the "cloud.env"
             vault note, install it on the box, restart lchat-cloud, confirm.
             --rotate re-mints the secret of the existing credential.
EOF
  exit 2
}

area="${1:-}"; [ $# -gt 0 ] && shift
cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$area" = carloku ] || usage
rotate=no
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) rotate=yes ;;
    -h|--help) usage ;;
    *) say "ops cloud: unknown argument $1"; usage ;;
  esac
  shift
done

on_box() { ssh -o ConnectTimeout=10 -o BatchMode=yes "$CLOUD_BOX" "$@"; }

# The running cloud's own word: its CURRENT process's journal (scoped to the
# unit's invocation id), so a line from a run before a restart never counts.
cloud_says_on() {
  on_box 'id=$(systemctl show -p InvocationID --value lchat-cloud); [ -n "$id" ] && journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID="$id" 2>/dev/null | grep -c "carloku plan push on"' 2>/dev/null \
    | awk '{ exit !($1 > 0) }'
}

own_terminal_or_die() {
  if [ -n "${CLAUDECODE:-}" ]; then
    die "configure is an own-terminal verb — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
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

case "$cmd" in
status)
  need jq
  if cloud_says_on; then echo "cloud ($CLOUD_BOX): carloku plan push ON (this boot's log)"
  else echo "cloud ($CLOUD_BOX): carloku plan push OFF — ./deploy/ops cloud carloku configure (own terminal)"; fi
  echo "note: this opened an operator SSH session — ledger why-entry: ops ledger \"…\""
  ;;

configure)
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
