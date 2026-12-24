#!/usr/bin/env sh
# 🤖 ops admin — the site Eleven's own operators use, admin.elevenmessenger.com
# (docs/admin.md): set it up, and let an operator's device in.
#
#   ./deploy/ops admin status                      # read-only: what's there, what answers
#   ./deploy/ops admin setup [--operators "…"] [--reply-to <addr>] [--to <ip>] [--rotate]
#                                                  # DRY RUN: prints every step, changes nothing
#   ./deploy/ops admin setup … --apply             # OWN TERMINAL ONLY (Bitwarden unlock)
#   ./deploy/ops admin link <email> [--replace]    # OWN TERMINAL ONLY: prints one link
#
# What this encodes that prose would otherwise carry:
#   - The order. Settings go in the vault first (the only readable copy), then
#     the app is made and shipped, then cloud and home learn the admin's two
#     keys, and only then does the site get an instance and a public name. So
#     it's never reachable half set up, and a failure early on leaves cloud
#     and home as they were.
#   - Who holds what. Cloud gets a token that only reads its report. Home gets
#     the SHA-256 of a key that only asks for invitations. The admin gets both
#     keys, and the PUBLIC half of the link key. The private half stays in its
#     own Bitwarden note and goes to no server.
#   - The app, the instance, the name and DNS are `ops carloku service <verb>
#     admin`, the same verbs every other service moved with.
#   - Safe to run again: whatever is already there is reused. A stopped run
#     picks up where it was. --rotate replaces all three keys.
#   - If cloud or home doesn't come back on its new setting, that note and
#     bundle go back to what they were.
#   - No secret is ever printed or put on a command line: they move through
#     shell variables, jq's env.*, bw's stdin and curl's stdin (-H @-). The one
#     time a key touches disk is `lchat admin keygen`, into a private temp
#     folder that's removed on the way out. The one thing printed is the link
#     `link` makes, which is meant for the person at the keyboard.
#   - `setup --apply` and `link` refuse to run inside an agent shell
#     (CLAUDECODE) or without a terminal; agent transcripts are public.
#     LCHAT_OPS_ADMIN_TEST lifts that for test/ops-admin.test.mjs.
#
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

ADMIN_HOST=admin.elevenmessenger.com
ADMIN_URL="https://$ADMIN_HOST"
CLOUD_URL="${LCHAT_OPS_ADMIN_CLOUD_URL:-https://cloud.elevenmessenger.com}"
HOME_HOST=home.elevenmessenger.com
HOME_URL="${LCHAT_OPS_ADMIN_HOME_URL:-https://$HOME_HOST}"
CARLOKU_ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
APP=eleven-admin
INSTANCE="$APP.${CARLOKU_SERVICE_DOMAIN:-bdr.oncarlos.com}"
INVITE_PATH=/api/operator/space-invites   # internal/homeinvite Path
SERVICE_SH="${LCHAT_OPS_ADMIN_SERVICE_SH:-$here/ops-carloku-service.sh}"
SPACEINVITE_SH="${LCHAT_OPS_ADMIN_SPACEINVITE_SH:-$here/ops-spaceinvite.sh}"
LCHAT_BIN="${LCHAT_OPS_ADMIN_BIN:-}"      # built from this checkout unless given

say() { printf '%s\n' "$*" >&2; }
die() { say "ops admin: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'USAGE'
usage: ops admin status
       ops admin setup [--operators "Name <email>, Name <email>"] [--reply-to <addr>]
                       [--to <ip>] [--rotate] [--apply]
       ops admin link <email> [--replace]     (own terminal only)

  status  read-only: does the site answer, and do cloud and home know it?
  setup   prints every DNS, app and secret step, and changes nothing. With
          --apply (own terminal only) it does them. Safe to run again.
            --operators  who may sign in. Needed the first time, then kept in
                         the "admin.env" note. Give the whole list to change it.
            --reply-to   where answers to an invitation go (first time:
                         team@elevenmessenger.com)
            --to         the server's address (default: the one home is on)
            --rotate     replace the site's keys. Signed-in devices stay.
  link    print a link that lets one operator set up one device. It works
          once, for 24 hours. --replace shuts out the devices they had.
USAGE
  exit 2
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
operators="" reply_to="" to="" email="" rotate=no replace=no apply=no
while [ $# -gt 0 ]; do
  case "$1" in
    --operators) [ $# -ge 2 ] || usage; operators="$2"; shift ;;
    --reply-to) [ $# -ge 2 ] || usage; reply_to="$2"; shift ;;
    --to) [ $# -ge 2 ] || usage; to="$2"; shift ;;
    --rotate) rotate=yes ;;
    --replace) replace=yes ;;
    --apply) apply=yes ;;
    -h|--help) usage ;;
    -*) say "ops admin: unknown argument $1"; usage ;;
    *) [ -z "$email" ] || usage; email="$1" ;;
  esac
  shift
done

# --- what's true now (all read-only) --------------------------------------------
code_of() { curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true; }

# code_with <key> <url>: the answer to a request carrying that key.
code_with() {
  printf 'Authorization: Bearer %s\n' "$1" \
    | curl -sS --max-time 20 -H @- -o /dev/null -w '%{http_code}' "$2" 2>/dev/null || true
}

# build_has <url> <file>: is that file in the build running there? The admin
# needs the halves of it that live in cloud and home.
build_has() {
  _b="$(curl -fsS --max-time 15 "$1/healthz" 2>/dev/null | sed -n 's/^ok \([0-9a-f][0-9a-f]*\).*/\1/p' | head -1)"
  { [ -n "$_b" ] && git -C "$root" cat-file -e "$_b^{commit}" 2>/dev/null; } || { echo unknown; return; }
  if git -C "$root" cat-file -e "$_b:$2" 2>/dev/null; then echo yes; else echo no; fi
}

home_signs() {  # can home make space invites at all? (ops spaceinvite)
  case "$(curl -sS --max-time 15 "$HOME_URL/api/space-invites/ops-probe.x" 2>/dev/null | jq -r '.reason // empty' 2>/dev/null)" in
    invalid|expired) echo on ;;
    unavailable) echo off ;;
    *) echo unknown ;;
  esac
}

home_listens() {  # does home take requests from an admin? (needs a key: 401)
  case "$(code_of "$HOME_URL$INVITE_PATH")" in
    401) echo on ;;
    404) echo off ;;
    *) echo unknown ;;
  esac
}

address_of() { dig +short A "$1" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true; }
app_exists() { carlos apps list --account "$CARLOKU_ACCOUNT" 2>/dev/null | awk '{print $1}' | grep -qx "$APP"; }
instance_exists() { carlos instances list --account "$CARLOKU_ACCOUNT" --app "$APP" 2>/dev/null | grep -qw "$INSTANCE"; }
site_up() { case "$(curl -fsS --max-time 15 "$ADMIN_URL/healthz" 2>/dev/null || true)" in "ok "?*) return 0 ;; esac; return 1; }

# landed: this checkout is clean and on main, which is all Carloku is sent.
landed() {
  [ -z "$(git -C "$root" status --porcelain 2>/dev/null)" ] || return 1
  git -C "$root" fetch -q origin main 2>/dev/null || true
  git -C "$root" merge-base --is-ancestor HEAD origin/main 2>/dev/null
}

# --- input checks -----------------------------------------------------------------
count_operators() { printf '%s\n' "$1" | tr ',' '\n' | grep -c '@' || true; }

check_operators() {
  _bad="$(printf '%s\n' "$1" | tr ',' '\n' \
    | grep -cvE '^ *[^][<>@"\\:;(),]*[^][<>@"\\:;(), ] +<[^<>@ "\\]+@[^<>@ "\\]+\.[^<>@ "\\]+> *$' || true)"
  [ "$_bad" = 0 ] || die '--operators must be a list like "Sam Byrne <sam@example.com>, Jo Park <jo@example.com>"'
}

check_address() {
  printf '%s\n' "$1" | grep -Eqx '[^<>@ "\\,]+@[^<>@ "\\,]+\.[^<>@ "\\,]+' || die "$2 must be an email address"
  [ "$(printf '%s\n' "$1" | wc -l | tr -d ' ')" = 1 ] || die "$2 must be one email address"
}

# --- Bitwarden ----------------------------------------------------------------------
own_terminal_or_die() {
  [ -z "${LCHAT_OPS_ADMIN_TEST:-}" ] || return 0
  [ -z "${CLAUDECODE:-}" ] \
    || die "$1 is an own-terminal verb — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
  { [ -t 0 ] && [ -t 2 ]; } || die "$1 needs a terminal (Bitwarden unlock) — run it in your own terminal."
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

# find_note <exact name>: the id of the one note with that name, "" if none.
# A lookup that fails is an error, never "none": that would make a second copy.
find_note() {
  items="$(bw_run 30 list items --search "$1" 2>/dev/null)" || die "couldn't list Bitwarden items"
  ids="$(printf '%s' "$items" | jq -r --arg n "$1" '.[] | select(.name == $n) | .id')" \
    || die "couldn't read Bitwarden's list of items"
  case "$(printf '%s\n' "$ids" | grep -c . || true)" in
    0) printf '' ;;
    1) printf '%s\n' "$ids" ;;
    *) die "more than one Bitwarden item is named '$1' — trash the stale copy in the vault first" ;;
  esac
}

must_find_note() {
  _id="$(find_note "$1")" || exit 1
  [ -n "$_id" ] || die "no Bitwarden item named exactly '$1' (vault contract: deploy/vault-items.sh)"
  printf '%s\n' "$_id"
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

# save_note <id or ""> <name> <text>: written, then read back.
save_note() {
  if [ -n "$1" ]; then write_note "$1" "$3"; else create_note "$2" "$3"; fi \
    || die "writing the '$2' note failed — nothing has changed on any server"
  _id="$(must_find_note "$2")" || exit 1
  [ "$(note_text "$_id")" = "$3" ] || die "the '$2' note didn't read back as written — nothing has changed on any server"
  echo "  note '$2' written"
}

env_value() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }

# merge_env <env text> <KEY> <value>: that one line set, the rest untouched.
merge_env() {
  if printf '%s\n' "$1" | grep -qxF "$2=$3"; then printf '%s\n' "$1"; return; fi
  [ -z "$1" ] || printf '%s\n' "$1" | grep -v -E "^$2=" || true
  printf '%s=%s\n' "$2" "$3"
}

new_key() {
  _k="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
  [ "${#_k}" -ge 40 ] || die "openssl rand produced nothing"
  printf '%s' "$_k"
}
sha256_hex() { openssl dgst -sha256 -r | cut -d' ' -f1; }

# lchat_ready: the lchat binary that makes link keys and links.
work=""
trap '[ -z "$work" ] || rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
lchat_ready() {
  umask 077
  work="$(mktemp -d)"
  [ -z "$LCHAT_BIN" ] || return 0
  need go
  say "  building lchat from this checkout"
  LCHAT_BIN="$work/lchat"
  (cd "$root" && GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" go build -p 4 -o "$LCHAT_BIN" ./cmd/lchat) || die "building lchat failed"
}

restart_app() {  # restart_app <app> <bundle>
  carlos restart --account "$CARLOKU_ACCOUNT" --app "$1" --environment "$2" --message "ops admin: setup" --no-prompt >&2
}
write_bundle() { "$SERVICE_SH" env "$1" --apply >&2 && restart_app "$2" "$1"; }

# teach <cloud|home> <app> <note id> <note name> <old env> <new env> <check> <KEY…>
# One live service learns its new settings: note, bundle, restart, check. If
# the check never passes, everything goes back. KEYs are the settings it may
# have gained, unset again when the old env didn't have them.
teach() {
  _svc="$1" _app="$2" _id="$3" _note="$4" _old="$5" _new="$6" _check="$7"
  shift 7
  if [ "$_old" = "$_new" ] && "$_check"; then echo "  $_svc already has them"; return 0; fi
  _why=""
  if [ "$_old" != "$_new" ]; then
    write_note "$_id" "$_new" || _why="writing the '$_note' note failed"
    [ -n "$_why" ] || [ "$(note_text "$_id")" = "$_new" ] || _why="the '$_note' note didn't read back as written"
  fi
  [ -n "$_why" ] || write_bundle "$_svc" "$_app" || _why="writing $_svc's bundle or restarting it failed"
  if [ -z "$_why" ]; then
    echo "  $_svc restarted, waiting for it to answer on the new settings"
    _i=0
    while [ $_i -lt 20 ]; do
      _i=$((_i + 1))
      sleep 3
      if "$_check"; then echo "  $_svc has them"; return 0; fi
    done
    _why="$_svc didn't answer on the new settings within a minute"
  fi
  say "ops admin: $_why — putting $_svc back"
  if write_note "$_id" "$_old"; then say "  note '$_note' restored"
  else say "  COULD NOT restore the '$_note' note — restore its previous content by hand"; fi
  for _k in "$@"; do
    printf '%s\n' "$_old" | grep -q "^$_k=" && continue
    # Sealed or plain, whichever it was written as; the other is a no-op.
    carlos secrets unset --account "$CARLOKU_ACCOUNT" --app "$_app" --environment "$_svc" "$_k" >/dev/null 2>&1 || true
    carlos env unset --account "$CARLOKU_ACCOUNT" --app "$_app" --environment "$_svc" --no-prompt "$_k" >/dev/null 2>&1 || true
  done
  if write_bundle "$_svc" "$_app"; then say "  $_svc's bundle restored, and restarted"
  else say "  COULD NOT restore $_svc's bundle — run: ./deploy/ops carloku service env $_svc --apply"; fi
  die "stopped. Nothing was given a public name by this run. Fix the cause, then run setup again."
}

case "$cmd" in

status)
  [ -z "$email" ] || usage
  need curl; need dig; need jq
  a="$(address_of "$ADMIN_HOST")"
  echo "address:  $ADMIN_HOST → ${a:-no DNS record}"
  if [ -n "$a" ] && site_up; then echo "site:     up"; else echo "site:     not answering"; fi
  case "$(code_of "$CLOUD_URL/api/report")" in
    401) echo "cloud:    has the report (whether the site's token opens it shows on the site itself)" ;;
    404) echo "cloud:    this build has no report" ;;
    *) echo "cloud:    unreachable" ;;
  esac
  case "$(home_listens)" in
    on) echo "home:     takes invitations from the site" ;;
    off) echo "home:     doesn't take invitations from the site" ;;
    *) echo "home:     unreachable" ;;
  esac
  ;;

setup)
  [ -z "$email" ] || usage
  [ -z "$operators" ] || check_operators "$operators"
  [ -z "$reply_to" ] || check_address "$reply_to" "--reply-to"
  need curl; need dig; need jq; need git
  [ -n "$to" ] || to="$(address_of "$HOME_HOST")"
  printf '%s\n' "$to" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}' || die "couldn't tell which address $HOME_HOST is on — give it with --to <ip>"

  if [ "$apply" = no ]; then
    tick() { printf '  %-8s %s\n' "$1" "$2"; }
    echo "DRY RUN. Nothing below has been done. --apply does it, in your own terminal."
    echo
    echo "Before it can start"
    if landed; then tick ok "this checkout is clean and on main"; else tick "NOT YET" "run it from a clean checkout of main that has the admin site"; fi
    case "$(build_has "$CLOUD_URL" internal/cloud/report.go)" in
      yes) tick ok "cloud's build has the report" ;;
      no) tick "NOT YET" "cloud's build has no report: ./deploy/ops carloku deploy eleven-cloud" ;;
      *) tick "?" "couldn't tell which build cloud is on" ;;
    esac
    case "$(build_has "$HOME_URL" home/invitesend.go)" in
      yes) tick ok "home's build can send invitations for the site" ;;
      no) tick "NOT YET" "home's build can't send invitations for the site: ./deploy/ops carloku deploy eleven-home" ;;
      *) tick "?" "couldn't tell which build home is on" ;;
    esac
    if [ -n "$operators" ]; then tick ok "$(count_operators "$operators") operator(s) given"
    else tick "?" "--operators not given: needed the first time, then kept in the note"; fi
    if command -v carlos >/dev/null 2>&1; then
      if app_exists; then tick ok "app $APP exists, and is reused"; else tick new "app $APP doesn't exist yet"; fi
    else tick "NOT YET" "the carlos CLI is missing: brew install carlosframework/tap/carlos"; fi
    a="$(address_of "$ADMIN_HOST")"
    if [ -z "$a" ]; then tick new "$ADMIN_HOST has no DNS record yet"
    elif [ "$a" = "$to" ]; then tick ok "$ADMIN_HOST already points at $to"
    else tick look "$ADMIN_HOST points at $a now, and would move to $to"; fi
    cat <<PLAN

1. Secrets, in Bitwarden (asks for your master password; no value is shown)
   note "$BW_ITEM_ADMIN_LINK_KEY"   new key that signs operator links. It goes to no server.
   note "$BW_ITEM_ADMIN_ENV"        the site's settings:
     LCHAT_ADMIN_ORIGIN           $ADMIN_URL
     LCHAT_ADMIN_OPERATORS        who may sign in
     LCHAT_ADMIN_LINK_PUBLIC_KEY  checks operator links
     LCHAT_ADMIN_CLOUD_URL        $CLOUD_URL
     LCHAT_ADMIN_CLOUD_TOKEN      new secret, reads cloud's report and nothing else
     LCHAT_ADMIN_HOME_URL         $HOME_URL
     LCHAT_ADMIN_INVITE_KEY       new secret, asks home for an invitation and nothing else
   Anything already in these notes is kept$([ "$rotate" = no ] || echo ", except the three keys (--rotate)").

2. The app, on Carloku (ops carloku service app admin --apply)
   create $APP on fleet/eleven, turn on instances, ship this commit of main

3. The site's settings (ops carloku service env admin --apply)
   write note "$BW_ITEM_ADMIN_ENV" to $APP's bundle "admin"

4. Cloud learns the report token, and restarts
   note "$BW_ITEM_CLOUD_ENV" and eleven-cloud's bundle "cloud":
     LCHAT_CLOUD_REPORT_TOKEN     the same value as LCHAT_ADMIN_CLOUD_TOKEN
   check: the report opens with it. If not, cloud is put back.

5. Home learns the invitation key, and restarts
PLAN
    case "$(home_signs)" in
      on) echo "   home can already make space invites" ;;
      off) echo "   first: ops spaceinvite configure (home can't make space invites yet; one extra restart)" ;;
      *) echo "   first: ops spaceinvite configure, if home can't make space invites yet" ;;
    esac
    cat <<PLAN
   note "$BW_ITEM_HOME_ENV" and eleven-home's bundle "home":
     LCHAT_HOME_INVITE_SEND_KEY_SHA256  the SHA-256 of LCHAT_ADMIN_INVITE_KEY, never the key
     LCHAT_HOME_INVITE_REPLY_TO         ${reply_to:-team@elevenmessenger.com, unless the note has another}
   check: the key is accepted (sends nothing). If not, home is put back.

6. The address (ops carloku service cutover admin --to $to --apply)
   create instance  $INSTANCE, and wait for it to answer
   attach name      $ADMIN_HOST → $INSTANCE
   DNS, TXT         the proof Carloku asks for, if it asks
   DNS, A           $ADMIN_HOST → $to (TTL 60)
   wait for its certificate, a few minutes

7. Let people in (ops admin link <email>, once for each device)

Undo the address: ./deploy/ops carloku service rollback admin --apply
PLAN
    exit 0
  fi

  own_terminal_or_die "setup --apply"
  need openssl; need carlos "brew install carlosframework/tap/carlos, or ~/bin/carlos"

  # 0. Everything that can fail before anything changes.
  landed || die "run it from a clean checkout of main (that's what gets shipped)"
  [ "$(build_has "$CLOUD_URL" internal/cloud/report.go)" = yes ] \
    || die "cloud isn't on a build with the report — ./deploy/ops carloku deploy eleven-cloud (or run git fetch, if it's newer than this checkout)"
  [ "$(build_has "$HOME_URL" home/invitesend.go)" = yes ] \
    || die "home isn't on a build that can send invitations for the site — ./deploy/ops carloku deploy eleven-home (or run git fetch, if it's newer than this checkout)"
  carlos apps list --account "$CARLOKU_ACCOUNT" >/dev/null 2>&1 || die "carlos can't list the account's apps — carlos login"
  bw_ready_or_die
  aid="$(find_note "$BW_ITEM_ADMIN_ENV")"
  kid="$(find_note "$BW_ITEM_ADMIN_LINK_KEY")"
  cid="$(must_find_note "$BW_ITEM_CLOUD_ENV")"
  hid="$(must_find_note "$BW_ITEM_HOME_ENV")"
  cloud_old="$(note_text "$cid")"
  env_value "$cloud_old" LCHAT_CLOUD_BASE_DOMAIN | grep -q . || die "the '$BW_ITEM_CLOUD_ENV' note has no LCHAT_CLOUD_BASE_DOMAIN line — it isn't cloud's env, or is cut short"
  env_value "$(note_text "$hid")" LCHAT_HOME_ORIGIN | grep -q . || die "the '$BW_ITEM_HOME_ENV' note has no LCHAT_HOME_ORIGIN line — it isn't home's env, or is cut short"
  # A note that's there but reads back empty is a failed read, or one emptied
  # by hand. Writing over it could lose the only copy, so stop.
  admin_old="" link_key=""
  [ -z "$aid" ] || { admin_old="$(note_text "$aid")"; [ -n "$admin_old" ] || die "the '$BW_ITEM_ADMIN_ENV' note reads as empty — check it in the vault (trash it to start over)"; }
  [ -z "$kid" ] || { link_key="$(note_text "$kid")"; [ -n "$link_key" ] || die "the '$BW_ITEM_ADMIN_LINK_KEY' note reads as empty — check it in the vault (trash it to start over)"; }
  [ -n "$operators" ] || operators="$(env_value "$admin_old" LCHAT_ADMIN_OPERATORS)"
  [ -n "$operators" ] || die 'the first setup needs --operators "Name <email>, Name <email>"'
  check_operators "$operators"

  # 1. The vault.
  echo "1. Secrets, in Bitwarden"
  pub="$(env_value "$admin_old" LCHAT_ADMIN_LINK_PUBLIC_KEY)"
  if [ "$rotate" = yes ] || [ -z "$pub" ] || [ -z "$link_key" ]; then
    lchat_ready
    pub="$("$LCHAT_BIN" admin keygen --out "$work/link.key" | sed -n 's/^LCHAT_ADMIN_LINK_PUBLIC_KEY=//p')"
    link_key="$(cat "$work/link.key")"
    rm -f "$work/link.key"
    { [ -n "$pub" ] && [ -n "$link_key" ]; } || die "lchat admin keygen made no key"
    save_note "$kid" "$BW_ITEM_ADMIN_LINK_KEY" "$link_key"
  fi
  link_key=""
  token="$(env_value "$admin_old" LCHAT_ADMIN_CLOUD_TOKEN)"
  invite_key="$(env_value "$admin_old" LCHAT_ADMIN_INVITE_KEY)"
  { [ "$rotate" = no ] && [ -n "$token" ]; } || token="$(new_key)"
  { [ "$rotate" = no ] && [ -n "$invite_key" ]; } || invite_key="$(new_key)"
  admin_new="$admin_old"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_ORIGIN "$ADMIN_URL")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_OPERATORS "$operators")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_LINK_PUBLIC_KEY "$pub")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_CLOUD_URL "$CLOUD_URL")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_CLOUD_TOKEN "$token")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_HOME_URL "$HOME_URL")"
  admin_new="$(merge_env "$admin_new" LCHAT_ADMIN_INVITE_KEY "$invite_key")"
  if [ "$admin_new" = "$admin_old" ]; then echo "  notes already complete"
  else save_note "$aid" "$BW_ITEM_ADMIN_ENV" "$admin_new"; fi

  # 2–3. The app and its settings. Nobody can reach it yet.
  echo "2. The app"
  if app_exists && instance_exists; then echo "  $APP is already running (ship a new build with: ./deploy/ops carloku deploy $APP)"
  else "$SERVICE_SH" app admin --apply || die "making the app failed — nothing else has changed; run setup again"; fi
  echo "3. The site's settings"
  "$SERVICE_SH" env admin --apply || die "writing the site's bundle failed — cloud and home are unchanged; run setup again"

  # 4. Cloud.
  echo "4. Cloud learns the report token"
  cloud_knows() { [ "$(code_with "$token" "$CLOUD_URL/api/report")" = 200 ]; }
  teach cloud eleven-cloud "$cid" "$BW_ITEM_CLOUD_ENV" "$cloud_old" \
    "$(merge_env "$cloud_old" LCHAT_CLOUD_REPORT_TOKEN "$token")" cloud_knows LCHAT_CLOUD_REPORT_TOKEN
  cloud_old=""

  # 5. Home. Its own key for signing invites comes first.
  echo "5. Home learns the invitation key"
  case "$(home_signs)" in
    on) ;;
    off) "$SPACEINVITE_SH" configure || die "turning on home's space invites failed — run setup again" ;;
    *) die "couldn't tell whether home can make space invites ($HOME_URL) — run setup again" ;;
  esac
  home_old="$(note_text "$hid")"
  [ -n "$reply_to" ] || reply_to="$(env_value "$home_old" LCHAT_HOME_INVITE_REPLY_TO)"
  [ -n "$reply_to" ] || reply_to=team@elevenmessenger.com
  check_address "$reply_to" "the reply address"
  home_new="$(merge_env "$home_old" LCHAT_HOME_INVITE_SEND_KEY_SHA256 "$(printf '%s' "$invite_key" | sha256_hex)")"
  home_new="$(merge_env "$home_new" LCHAT_HOME_INVITE_REPLY_TO "$reply_to")"
  # Asks which of one made-up invitation has been used: sends nothing.
  home_knows() { [ "$(code_with "$invite_key" "$HOME_URL$INVITE_PATH?id=opsprobe0000")" = 200 ]; }
  teach home eleven-home "$hid" "$BW_ITEM_HOME_ENV" "$home_old" "$home_new" home_knows \
    LCHAT_HOME_INVITE_SEND_KEY_SHA256 LCHAT_HOME_INVITE_REPLY_TO
  home_old="" home_new=""

  # 6. The address, or a restart when it already has one.
  echo "6. The address"
  if ! instance_exists; then
    "$SERVICE_SH" cutover admin --to "$to" --apply || die "giving the site its address failed — run setup again to pick it up"
  elif ! site_up; then
    echo "  $INSTANCE exists but $ADMIN_URL doesn't answer: picking up from there"
    restart_app "$APP" admin || die "restarting the site failed"
    "$SERVICE_SH" cutover admin --to "$to" --resume --apply || die "giving the site its address failed — run setup again to pick it up"
  else
    restart_app "$APP" admin || die "restarting the site failed"
    i=0
    until sleep 3; site_up; do
      i=$((i + 1))
      [ $i -lt 20 ] || die "the site didn't come back — carlos logs --account $CARLOKU_ACCOUNT --app $APP --since 10m"
    done
    echo "  restarted on the new settings"
  fi
  token="" invite_key="" admin_new="" admin_old=""
  echo
  echo "ops admin: $ADMIN_URL is up, for $(count_operators "$operators") operator(s)."
  echo "Let each device in: ./deploy/ops admin link <email>"
  ;;

link)
  [ -n "$email" ] || usage
  check_address "$email" "<email>"
  own_terminal_or_die link
  need jq
  bw_ready_or_die
  aid="$(must_find_note "$BW_ITEM_ADMIN_ENV")"
  kid="$(must_find_note "$BW_ITEM_ADMIN_LINK_KEY")"
  admin_env="$(note_text "$aid")"
  # The site would refuse a link for anyone else, so say so now.
  env_value "$admin_env" LCHAT_ADMIN_OPERATORS | tr 'A-Z' 'a-z' | grep -qF "<$(printf '%s' "$email" | tr 'A-Z' 'a-z')>" \
    || die "$email isn't on the operator list — ./deploy/ops admin setup --operators \"…\" --apply"
  origin="$(env_value "$admin_env" LCHAT_ADMIN_ORIGIN)"
  admin_env=""
  key="$(note_text "$kid")"
  [ -n "$key" ] || die "the '$BW_ITEM_ADMIN_LINK_KEY' note is empty — ./deploy/ops admin setup --rotate --apply"
  lchat_ready
  set -- admin operator-link --origin "$origin" --email "$email"
  [ "$replace" = no ] || set -- "$@" --replace
  say "This opens Eleven's admin for whoever has it. It works once, for 24 hours. Send it privately:"
  LCHAT_ADMIN_LINK_PRIVATE_KEY="$key" "$LCHAT_BIN" "$@"
  ;;

""|-h|--help|help) usage ;;
*) usage ;;
esac
