#!/usr/bin/env sh
# 🤖 ops homesupport — the operator's support lookup on home
# (home/supportlookup.go): which ways in a member's account actually has,
# for when someone writes in saying they can't get back in.
#
#   ./deploy/ops homesupport status              # read-only: is the lookup on?
#   ./deploy/ops homesupport configure [--rotate] # OWN TERMINAL ONLY (Bitwarden unlock)
#   ./deploy/ops homesupport account <code>      # OWN TERMINAL ONLY — one account's summary
#
# The code is the member's account id. Their Ways to unlock / locked card
# shows it; ask them to send it. The answer is counts and kinds only (device
# keys, passkeys and how many still exist, a phrase or not, sign-in methods
# by kind, signed-in browsers, live approval requests) — never a key, an id,
# an email or a device name.
#
# What this encodes that prose would otherwise carry:
#   - Home stores only the SHA-256 of the support key (LCHAT_HOME_SUPPORT_
#     KEY_SHA256, the admin-token rule). The key itself lives in its own
#     Bitwarden secure note, "home-support.key", never in home.env: home.env
#     IS home's env, so anything in it lands in home's process.
#   - Vault FIRST, then home's Carloku bundle from the home.env note (the
#     `ops carloku service env home --apply` verb), then a restart, then a
#     probe. A home that doesn't come up with the lookup on is rolled back.
#   - Idempotent: a key already in the vault is reused unless --rotate.
#   - No secret is ever printed or put on a command line: the key moves
#     through shell variables, jq's env.*, bw's stdin and curl's stdin
#     (-H @-). configure and account refuse to run inside an agent shell
#     (CLAUDECODE) or without a terminal; agent transcripts are public.
#     LCHAT_HOMESUPPORT_TEST lifts that guard for test/ops-homesupport.test.mjs.
#
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

HOME_URL="${LCHAT_HOMESUPPORT_HOME_URL:-https://home.elevenmessenger.com}"
CARLOKU_ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
HOME_APP=eleven-home
HOME_BUNDLE=home
SERVICE_SH="${LCHAT_HOMESUPPORT_SERVICE_SH:-$here/ops-carloku-service.sh}"
HASH_NAME=LCHAT_HOME_SUPPORT_KEY_SHA256

say() { printf '%s\n' "$*" >&2; }
die() { say "ops homesupport: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'EOF'
usage: ops homesupport status
       ops homesupport configure [--rotate]   (own terminal only)
       ops homesupport account <code>         (own terminal only)

  status     read-only: is production home's support lookup on?
  configure  make a support key (kept in the Bitwarden note
             "home-support.key"), put its SHA-256 in home's env (the
             "home.env" note, then home's Carloku bundle), restart, confirm.
             --rotate replaces the key.
  account    one account's ways in, as counts: the code is the account id
             the member reads from their Ways to unlock or locked screen.
EOF
  exit 2
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
rotate=no
code=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) rotate=yes ;;
    -h|--help) usage ;;
    -*) say "ops homesupport: unknown argument $1"; usage ;;
    *) [ -z "$code" ] || usage; code="$1" ;;
  esac
  shift
done

# probe — "on" (asks for a key), "off" (unconfigured or an older build: 404),
# or "unreachable".
probe() {
  c="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$HOME_URL/api/support/account/ops-probe-x" 2>/dev/null)" || { echo unreachable; return; }
  case "$c" in
    401) echo on ;;
    404) echo off ;;
    *) echo unreachable ;;
  esac
}

write_bundle() {
  "$SERVICE_SH" env home --apply >&2 \
    && carlos restart --account "$CARLOKU_ACCOUNT" --app "$HOME_APP" --environment "$HOME_BUNDLE" \
      --message "ops homesupport: support key" --no-prompt >&2
}

own_terminal_or_die() {
  if [ -n "${CLAUDECODE:-}" ] && [ -z "${LCHAT_HOMESUPPORT_TEST:-}" ]; then
    die "$cmd is an own-terminal verb — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
  fi
  if { [ ! -t 0 ] || [ ! -t 2 ]; } && [ -z "${LCHAT_HOMESUPPORT_TEST:-}" ]; then
    die "$cmd needs a terminal (Bitwarden unlock) — run it in your own terminal."
  fi
}

bw_ready_or_die() {
  need bw "brew install bitwarden-cli"
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked)
      BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"
      export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  bw_run 60 sync >/dev/null 2>&1 || say "  (bw sync failed — continuing on the local cache)"
}

# find_note <exact name> — the id of the one note with that name, "" if none.
find_note() {
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null \
    | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  case "$n" in
    0) printf '' ;;
    1) printf '%s\n' "$ids" ;;
    *) die "$n Bitwarden items are named '$1' — trash the stale copy in the vault first" ;;
  esac
}

note_text() { bw_run 30 get item "$1" 2>/dev/null | jq -r '.notes // ""'; }

write_note() {  # write_note <id> <text>
  bw_run 30 get item "$1" | OPS_NOTES="$2" jq '.notes = env.OPS_NOTES' \
    | bw encode | bw_run_stdin 60 edit item "$1" >/dev/null
}

create_note() {  # create_note <name> <text>
  bw_run 30 get template item | OPS_NOTES="$2" jq --arg n "$1" \
    '.type = 2 | .name = $n | .notes = env.OPS_NOTES | .secureNote = {type: 0} | .login = null' \
    | bw encode | bw_run_stdin 60 create item >/dev/null
}

merge_env() {  # merge_env <env text> <KEY> <new line>
  printf '%s\n' "$1" | grep -v -E "^$2=" || true
  printf '%s\n' "$3"
}

sha256_hex() { openssl dgst -sha256 -r | cut -d' ' -f1; }

case "$cmd" in

status)
  need curl
  case "$(probe)" in
    on) echo "production home ($HOME_URL): support lookup ON" ;;
    off) echo "production home ($HOME_URL): support lookup OFF — ./deploy/ops homesupport configure (or deploy a home that has it)" ;;
    *) echo "production home ($HOME_URL): unreachable" ;;
  esac
  ;;

configure)
  own_terminal_or_die
  need curl; need jq; need openssl; need carlos "brew install carlosframework/tap/carlos, or ~/bin/carlos"
  echo "ops homesupport: configuring production home ($HOME_URL)"
  [ "$(probe)" != unreachable ] || die "home is unreachable at $HOME_URL"
  bw_ready_or_die
  hid="$(find_note "$BW_ITEM_HOME_ENV")"
  [ -n "$hid" ] || die "no Bitwarden item named exactly '$BW_ITEM_HOME_ENV' (vault contract: deploy/vault-items.sh)"
  old_env="$(note_text "$hid")"
  printf '%s\n' "$old_env" | grep -Eq '^LCHAT_HOME_ORIGIN=.+' \
    || die "the '$BW_ITEM_HOME_ENV' note has no LCHAT_HOME_ORIGIN line — refusing to install from it"
  kid="$(find_note "$BW_ITEM_HOME_SUPPORT_KEY")"
  key=""
  [ -z "$kid" ] || key="$(note_text "$kid")"
  if [ -z "$key" ] || [ "$rotate" = yes ]; then
    [ "$rotate" = yes ] && say "  rotating: the old key stops working"
    key="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
    [ -n "$key" ] || die "openssl rand produced nothing"
    # Vault FIRST: the key exists nowhere else.
    if [ -n "$kid" ]; then write_note "$kid" "$key"; else create_note "$BW_ITEM_HOME_SUPPORT_KEY" "$key"; fi \
      || die "writing the '$BW_ITEM_HOME_SUPPORT_KEY' note failed — nothing installed"
    echo "  vault note '$BW_ITEM_HOME_SUPPORT_KEY' written"
  fi
  hash="$(printf '%s' "$key" | sha256_hex)"
  key=""
  new_env="$(merge_env "$old_env" "$HASH_NAME" "$HASH_NAME=$hash")"
  if [ "$new_env" = "$old_env" ] && [ "$(probe)" = on ]; then
    echo "ops homesupport: already configured and live — nothing to do (--rotate to replace the key)"
    exit 0
  fi
  note_written=no
  rollback() {
    say "ops homesupport: $1 — rolling back"
    if [ "$note_written" = yes ]; then
      write_note "$hid" "$old_env" && say "  home.env note restored" \
        || say "  COULD NOT restore the '$BW_ITEM_HOME_ENV' note — restore its previous content by hand"
      printf '%s\n' "$old_env" | grep -Eq "^$HASH_NAME=" || carlos secrets unset --account "$CARLOKU_ACCOUNT" \
        --app "$HOME_APP" --environment "$HOME_BUNDLE" "$HASH_NAME" >/dev/null 2>&1 || true
      write_bundle && say "  home's bundle restored and restarted" \
        || say "  COULD NOT restore home's bundle — run: ./deploy/ops carloku service env home --apply"
    fi
    exit 1
  }
  if [ "$new_env" != "$old_env" ]; then
    write_note "$hid" "$new_env" || die "writing the '$BW_ITEM_HOME_ENV' note failed — nothing installed"
    note_written=yes
    echo "  vault note '$BW_ITEM_HOME_ENV' updated (the hash only)"
  fi
  [ "$(note_text "$hid")" = "$new_env" ] || rollback "the home.env note didn't read back as written"
  write_bundle || rollback "writing home's Carloku bundle or restarting it failed"
  echo "  home restarted on Carloku — waiting for the lookup to come on"
  i=0
  while [ $i -lt 10 ]; do
    i=$((i + 1))
    sleep 3
    [ "$(probe)" = on ] && { echo "ops homesupport: support lookup on — ./deploy/ops homesupport account <code>"; exit 0; }
  done
  rollback "home did not come up with the support lookup on (is it a build that has it?)"
  ;;

account)
  [ -n "$code" ] || usage
  case "$code" in *[!A-Za-z0-9_-]*) die "a code is letters, digits, - and _ only" ;; esac
  own_terminal_or_die
  need curl; need jq
  [ "$(probe)" = on ] || die "production home's support lookup is off — ./deploy/ops homesupport status"
  bw_ready_or_die
  kid="$(find_note "$BW_ITEM_HOME_SUPPORT_KEY")"
  [ -n "$kid" ] || die "no '$BW_ITEM_HOME_SUPPORT_KEY' note — ./deploy/ops homesupport configure"
  key="$(note_text "$kid")"
  [ -n "$key" ] || die "the '$BW_ITEM_HOME_SUPPORT_KEY' note is empty — ./deploy/ops homesupport configure --rotate"
  body="$(printf 'Authorization: Bearer %s\n' "$key" \
    | curl -sS --max-time 20 -H @- -w '\n%{http_code}' "$HOME_URL/api/support/account/$code")" \
    || die "home unreachable"
  key=""
  status="$(printf '%s\n' "$body" | tail -1)"
  json="$(printf '%s\n' "$body" | sed '$d')"
  [ "$status" = 200 ] || die "home answered $status"
  printf '%s\n' "$json" | jq -r '
    def n(x): (x // 0 | tostring);
    if .exists | not then "No account with that code."
    else
      "Account: \(.account)",
      "Saved list: \(if .blob then "yes (\(.blob_versions) version(s) kept)" else "none yet" end)",
      (if .blob then
        "Unlocks it: \(n(.keys.devices)) device key(s), \(n(.keys.passkeys_live)) passkey(s) (\(n(.keys.passkeys)) wrap(s)), phrase: \(if .keys.phrase then "yes" else "no" end)\(if .keys.unknown > 0 then ", \(.keys.unknown) newer kind(s)" else "" end)"
       else empty end),
      "Sign-in methods: \(if (.anchors | length) == 0 then "none" else (.anchors | to_entries | map("\(.key) \(.value)") | join(", ")) end)",
      "Signed-in browsers and apps: \(.signed_in)\(if .newest_seen then ", newest seen \(.newest_seen | todate | .[0:10])" else "" end)",
      "Approval requests open: \(.approvals_live)",
      (if .nothing_unlocks then "WARNING: nothing can open the saved list. The member needs a fresh invite to each space."
       elif .devices_only then "WARNING: only device keys open it. If those devices lost their keys, only another device of theirs can approve; suggest a phrase once they are in."
       else empty end)
    end'
  ;;

""|-h|--help|help) usage ;;
*) usage ;;
esac
