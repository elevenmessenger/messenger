#!/usr/bin/env sh
# 🤖 ops spaceinvite — operator space invites (home/spaceinvite.go): links
# that let a brand-new person create their first space.
#
#   ./deploy/ops spaceinvite status                   # read-only: on or off?
#   ./deploy/ops spaceinvite configure [--rotate]     # OWN TERMINAL ONLY (Bitwarden unlock)
#   ./deploy/ops spaceinvite mint [Name] [--days N]   # OWN TERMINAL ONLY — prints one link
#   ./deploy/ops spaceinvite mint --uses N [--days N] # a shared link: N people, one space each
#
# Home accepts space invites when its env carries LCHAT_HOME_SPACE_INVITE_KEY
# (≥32 random bytes, base64). Invites are signed with that key; home only
# verifies them, so minting is local — `home space-invite` with the key in
# its environment — and needs no endpoint.
#
# What this encodes that prose would otherwise carry:
#   - Home runs on Carloku (app eleven-home, config bundle "home"; see
#     deploy/ops-carloku-service.sh). The key lives in the Bitwarden
#     "home.env" note — home's whole env (deploy/vault-items.sh) — so the
#     line is MERGED into the note FIRST, then the bundle is written from
#     the note by `ops carloku service env home --apply` (the one verb that
#     knows which keys are sealed), then home's instances are restarted.
#   - Home must be a build that knows space invites (#1651) before configure.
#     Every verb checks with the running home's public probe.
#   - Idempotent: a key already in the note is reused, never re-minted,
#     unless --rotate. Rotating voids every invite minted but not yet used.
#   - Never a half-applied change: if home doesn't come up accepting invites
#     on the new env, the vault note AND the bundle go back to what they were.
#   - No secret is ever printed, put on a command line, or written to local
#     disk: the key lives in shell variables and moves through pipes, jq's
#     env.*, bw's stdin, `carlos secrets set`'s stdin (inside the service
#     verb), and go's environment. The ONE thing
#     printed is the minted link itself (mint) — a capability meant for the
#     operator's own terminal.
#   - configure and mint refuse to run without a terminal or inside an agent
#     shell (CLAUDECODE): the Bitwarden unlock and the key belong in the
#     operator's own terminal, and agent transcripts are public.
#     (LCHAT_SPACEINVITE_TEST lifts that guard for
#     test/ops-spaceinvite.test.mjs, which drives the verb against stubs.)
#
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

HOME_URL="${LCHAT_SPACEINVITE_HOME_URL:-https://home.elevenmessenger.com}"
CARLOKU_ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
HOME_APP=eleven-home
HOME_BUNDLE=home
# The verb that writes home's bundle from the note (overridable for tests).
SERVICE_SH="${LCHAT_SPACEINVITE_SERVICE_SH:-$here/ops-carloku-service.sh}"
KEY_NAME=LCHAT_HOME_SPACE_INVITE_KEY

say() { printf '%s\n' "$*" >&2; }
die() { say "ops spaceinvite: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'EOF'
usage: ops spaceinvite status
       ops spaceinvite configure [--rotate]     (own terminal only)
       ops spaceinvite mint [Name] [--days N]   (own terminal only)
       ops spaceinvite mint --uses N [--days N] (own terminal only)

  status     read-only: does production home accept space invites?
  configure  put a space-invite key in home's env (the Bitwarden "home.env"
             note first, then home's Carloku bundle), restart home, confirm.
             --rotate replaces the key: every unused invite stops working.
  mint       print one space-invite link (default 14 days; -days 1–90).
             Name is optional — it greets them on the page and rides the
             link's #fragment, never a server.
             --uses N (2–50) mints a shared link instead: up to N new
             people can each make one space with it. It greets nobody by
             name, so it takes no Name.

Order: home (Carloku app eleven-home) on a build with space invites, then
configure, then mint as often as you like.
EOF
  exit 2
}

# --- arguments ----------------------------------------------------------------
cmd="${1:-}"
[ $# -gt 0 ] && shift
rotate=no
days=14
uses=1
name=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) rotate=yes ;;
    --days|-days) [ $# -ge 2 ] || usage; days="$2"; shift ;;
    --uses|-uses) [ $# -ge 2 ] || usage; uses="$2"; shift ;;
    -h|--help) usage ;;
    -*) say "ops spaceinvite: unknown argument $1"; usage ;;
    *) [ -z "$name" ] || usage; name="$1" ;;
  esac
  shift
done

# probe — what the RUNNING home says about space invites, from its public
# check endpoint: "on" (it verifies codes), "off" (no key), "absent" (a build
# that predates space invites), or "unreachable".
probe() {
  body="$(curl -sS --max-time 15 -w '\n%{http_code}' "$HOME_URL/api/space-invites/ops-probe.x" 2>/dev/null)" || { echo unreachable; return; }
  code="$(printf '%s\n' "$body" | tail -1)"
  case "$code" in
    200) ;;
    404) echo absent; return ;;
    *) echo unreachable; return ;;
  esac
  reason="$(printf '%s\n' "$body" | sed '$d' | jq -r '.reason // empty' 2>/dev/null || true)"
  case "$reason" in
    invalid|expired) echo on ;;
    unavailable) echo off ;;
    *) echo absent ;;
  esac
}

# write_bundle — home's Carloku bundle from the note, then a restart of the
# routes that read it (a bundle change reaches nothing until they cycle).
write_bundle() {
  "$SERVICE_SH" env home --apply >&2 \
    && carlos restart --account "$CARLOKU_ACCOUNT" --app "$HOME_APP" --environment "$HOME_BUNDLE" \
      --message "ops spaceinvite: space-invite key" --no-prompt >&2
}

own_terminal_or_die() {
  if [ -n "${CLAUDECODE:-}" ] && [ -z "${LCHAT_SPACEINVITE_TEST:-}" ]; then
    die "$cmd is an own-terminal verb — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
  fi
  if { [ ! -t 0 ] || [ ! -t 2 ]; } && [ -z "${LCHAT_SPACEINVITE_TEST:-}" ]; then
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

# note_id <exact name> — the one secure note with exactly this name.
note_id() {
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null \
    | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  case "$n" in
    1) printf '%s\n' "$ids" ;;
    0) die "no Bitwarden item named exactly '$1' (vault contract: deploy/vault-items.sh)" ;;
    *) die "$n Bitwarden items are named '$1' — trash the stale copy in the vault first" ;;
  esac
}

note_text() { bw_run 30 get item "$1" 2>/dev/null | jq -r '.notes // ""'; }

write_note() {  # write_note <id> <text>
  bw_run 30 get item "$1" | OPS_NOTES="$2" jq '.notes = env.OPS_NOTES' \
    | bw encode | bw_run_stdin 60 edit item "$1" >/dev/null
}

env_value() {
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# merge_env <env text> <KEY> <new line> — drop KEY, keep everything else as
# it was, append the new line.
merge_env() {
  printf '%s\n' "$1" | grep -v -E "^$2=" || true
  printf '%s\n' "$3"
}

# --- verbs ----------------------------------------------------------------------
case "$cmd" in

status)
  need curl; need jq
  case "$(probe)" in
    on) echo "production home ($HOME_URL): space invites ON" ;;
    off) echo "production home ($HOME_URL): space invites OFF (no key) — ops spaceinvite configure" ;;
    absent) echo "production home ($HOME_URL): build predates space invites — ops carloku deploy $HOME_APP" ;;
    *) echo "production home ($HOME_URL): unreachable" ;;
  esac
  ;;

configure)
  own_terminal_or_die
  need curl; need jq; need openssl; need carlos "brew install carlosframework/tap/carlos, or ~/bin/carlos"
  echo "ops spaceinvite: configuring production home ($HOME_URL)"
  state="$(probe)"
  case "$state" in
    absent) die "home predates space invites — deploy it first: ./deploy/ops carloku deploy $HOME_APP" ;;
    unreachable) die "home is unreachable at $HOME_URL" ;;
  esac
  bw_ready_or_die
  hid="$(note_id "$BW_ITEM_HOME_ENV")"
  old_env="$(note_text "$hid")"
  # A note missing home's RP origin isn't home's env (or is a truncated
  # copy); installing from it would orphan every passkey. Refuse.
  printf '%s\n' "$old_env" | grep -Eq '^LCHAT_HOME_ORIGIN=.+' \
    || die "the '$BW_ITEM_HOME_ENV' note has no LCHAT_HOME_ORIGIN line — refusing to install from it"
  has_key=no
  printf '%s\n' "$old_env" | grep -Eq "^$KEY_NAME=.+" && has_key=yes
  echo "  env has: space-invite key=$has_key"

  new_env="$old_env"
  if [ "$has_key" = no ] || [ "$rotate" = yes ]; then
    [ "$rotate" = yes ] && say "  rotating: every invite minted but not yet used stops working"
    key="$(openssl rand -base64 32)"
    [ -n "$key" ] || die "openssl rand produced nothing"
    new_env="$(merge_env "$old_env" "$KEY_NAME" "$KEY_NAME=$key")"
    key=""
  elif [ "$state" = on ]; then
    echo "ops spaceinvite: already configured and live — nothing to do (--rotate to replace the key)"
    exit 0
  else
    echo "  the vault has a key but home doesn't accept invites — reinstalling from the vault"
  fi

  bundle_touched=no
  note_written=no
  rollback() {
    say "ops spaceinvite: $1 — rolling back"
    if [ "$note_written" = yes ]; then
      write_note "$hid" "$old_env" && say "  vault note restored" \
        || say "  COULD NOT restore the '$BW_ITEM_HOME_ENV' note — restore its previous content by hand"
    fi
    if [ "$bundle_touched" = yes ]; then
      # The bundle verb only SETS keys, so a key this run added is unset by
      # hand; a rotated key goes back to the note's old value.
      [ "$has_key" = yes ] || carlos secrets unset --account "$CARLOKU_ACCOUNT" --app "$HOME_APP" \
        --environment "$HOME_BUNDLE" "$KEY_NAME" >/dev/null 2>&1 || true
      write_bundle && say "  home's bundle restored and restarted" \
        || say "  COULD NOT restore home's bundle — run: ./deploy/ops carloku service env home --apply"
    fi
    exit 1
  }

  # Vault FIRST: it is the only readable copy of home's env.
  if [ "$new_env" != "$old_env" ]; then
    write_note "$hid" "$new_env" || die "writing the '$BW_ITEM_HOME_ENV' note failed — nothing installed"
    note_written=yes
    echo "  vault note '$BW_ITEM_HOME_ENV' updated"
  fi
  # The bundle is written from what the vault now holds — bundle == vault.
  installed="$(note_text "$hid")"
  [ "$installed" = "$new_env" ] || rollback "the vault note didn't read back as written"
  bundle_touched=yes
  write_bundle || rollback "writing home's Carloku bundle or restarting it failed"
  echo "  home restarted on Carloku — waiting for it to accept invites"
  i=0
  live=no
  while [ $i -lt 10 ]; do
    i=$((i + 1))
    sleep 3
    [ "$(probe)" = on ] && { live=yes; break; }
  done
  [ "$live" = yes ] || rollback "home did not come up accepting space invites on the new env"
  echo "ops spaceinvite: production home accepts space invites — mint one: ./deploy/ops spaceinvite mint \"Name\""
  ;;

mint)
  own_terminal_or_die
  need curl; need jq; need go "the link is minted by home space-invite"
  case "$days" in ''|*[!0-9]*) die "--days must be a whole number of days (1–90)" ;; esac
  [ "$days" -ge 1 ] && [ "$days" -le 90 ] || die "--days must be 1–90"
  case "$uses" in ''|*[!0-9]*) die "--uses must be a whole number (1–50)" ;; esac
  [ "$uses" -ge 1 ] && [ "$uses" -le 50 ] || die "--uses must be 1–50"
  [ "$uses" -eq 1 ] || [ -z "$name" ] || die "a shared link (--uses) greets nobody by name — drop the Name"
  state="$(probe)"
  [ "$state" = on ] || die "production home doesn't accept space invites yet ($state) — ./deploy/ops spaceinvite status"
  bw_ready_or_die
  hid="$(note_id "$BW_ITEM_HOME_ENV")"
  key="$(env_value "$(note_text "$hid")" "$KEY_NAME")"
  [ -n "$key" ] || die "the '$BW_ITEM_HOME_ENV' note has no $KEY_NAME line — ./deploy/ops spaceinvite configure"
  if [ -n "$name" ]; then
    LCHAT_HOME_SPACE_INVITE_KEY="$key" GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" \
      sh -c 'cd "$1" && exec go run ./home space-invite -days "$2" -origin "$3" -for "$4"' mint "$root" "$days" "$HOME_URL" "$name"
  else
    LCHAT_HOME_SPACE_INVITE_KEY="$key" GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" \
      sh -c 'cd "$1" && exec go run ./home space-invite -days "$2" -origin "$3" -uses "$4"' mint "$root" "$days" "$HOME_URL" "$uses"
  fi
  ;;

""|-h|--help|help) usage ;;
*) usage ;;
esac
