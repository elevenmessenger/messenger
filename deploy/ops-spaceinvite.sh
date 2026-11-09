#!/usr/bin/env sh
# 🤖 ops spaceinvite — operator space invites (home/spaceinvite.go): links
# that let a brand-new person create their first space.
#
#   ./deploy/ops spaceinvite status                   # read-only: on or off?
#   ./deploy/ops spaceinvite configure [--rotate]     # OWN TERMINAL ONLY (Bitwarden unlock)
#   ./deploy/ops spaceinvite mint [Name] [--days N]   # OWN TERMINAL ONLY — prints one link
#
# Home accepts space invites when its env carries LCHAT_HOME_SPACE_INVITE_KEY
# (≥32 random bytes, base64). Invites are signed with that key; home only
# verifies them, so minting is local — `home space-invite` with the key in
# its environment — and needs no endpoint.
#
# What this encodes that prose would otherwise carry:
#   - The key lives in the Bitwarden "home.env" note — the complete copy of
#     /data/home.env (deploy/vault-items.sh). lchat-env-install REPLACES the
#     whole file, so the line is MERGED into the note, the note is written
#     FIRST, and the box is installed from what the vault then returns.
#   - Home must be a build that knows space invites (#1651) before configure
#     — it converges from the release feed: `ops publish`, then `ops ship`.
#     Every verb checks with the running home's public probe.
#   - Idempotent: a key already in the note is reused, never re-minted,
#     unless --rotate. Rotating voids every invite minted but not yet used.
#   - Never a half-applied change: if home doesn't come up accepting invites
#     on the new env, the box AND the vault note go back to what they were.
#   - No secret is ever printed, put on a command line, or written to local
#     disk: the key lives in shell variables and moves through pipes, jq's
#     env.*, bw's stdin, ssh's stdin, and go's environment. The ONE thing
#     printed is the minted link itself (mint) — a capability meant for the
#     operator's own terminal.
#   - configure and mint refuse to run without a terminal or inside an agent
#     shell (CLAUDECODE): the Bitwarden unlock and the key belong in the
#     operator's own terminal, and agent transcripts are public.
#     (LCHAT_SPACEINVITE_TEST lifts that guard for
#     test/ops-spaceinvite.test.mjs, which drives the verb against stubs.)
#
# configure opens a box SSH session — draft its why-entry with `ops ledger`.
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

HOME_URL="${LCHAT_SPACEINVITE_HOME_URL:-https://home.elevenmessenger.com}"
HOME_BOX="${LCHAT_HOME_BOX:-elevenbox}"
KEY_NAME=LCHAT_HOME_SPACE_INVITE_KEY

say() { printf '%s\n' "$*" >&2; }
die() { say "ops spaceinvite: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'EOF'
usage: ops spaceinvite status
       ops spaceinvite configure [--rotate]     (own terminal only)
       ops spaceinvite mint [Name] [--days N]   (own terminal only)

  status     read-only: does production home accept space invites?
  configure  put a space-invite key in home's env (the Bitwarden "home.env"
             note first, then the box), restart lchat-home, confirm.
             --rotate replaces the key: every unused invite stops working.
  mint       print one space-invite link (default 14 days; -days 1–90).
             Name is optional — it greets them on the page and rides the
             link's #fragment, never a server.

Order: home on a build with space invites (ops publish, ops ship), then
configure, then mint as often as you like.
EOF
  exit 2
}

# --- arguments ----------------------------------------------------------------
cmd="${1:-}"
[ $# -gt 0 ] && shift
rotate=no
days=14
name=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) rotate=yes ;;
    --days|-days) [ $# -ge 2 ] || usage; days="$2"; shift ;;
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

on_box() { ssh -o ConnectTimeout=10 -o BatchMode=yes "$HOME_BOX" "$@"; }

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
    absent) echo "production home ($HOME_URL): build predates space invites — ops publish, then ops ship" ;;
    *) echo "production home ($HOME_URL): unreachable" ;;
  esac
  ;;

configure)
  own_terminal_or_die
  need curl; need jq; need ssh; need openssl
  echo "ops spaceinvite: configuring production home ($HOME_URL)"
  state="$(probe)"
  case "$state" in
    absent) die "home predates space invites — it converges from the feed: ./deploy/ops publish, then ./deploy/ops ship" ;;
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

  box_touched=no
  note_written=no
  rollback() {
    say "ops spaceinvite: $1 — rolling back"
    if [ "$box_touched" = yes ]; then
      printf '%s\n' "$old_env" | on_box sudo -n /usr/local/sbin/lchat-env-install home >/dev/null \
        && on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-home \
        && say "  box env restored, lchat-home restarted" || say "  COULD NOT restore /data/home.env — reinstall it from the vault note"
    fi
    if [ "$note_written" = yes ]; then
      write_note "$hid" "$old_env" && say "  vault note restored" \
        || say "  COULD NOT restore the '$BW_ITEM_HOME_ENV' note — restore its previous content by hand"
    fi
    exit 1
  }

  # Vault FIRST: it is the only readable copy of /data/home.env.
  if [ "$new_env" != "$old_env" ]; then
    write_note "$hid" "$new_env" || die "writing the '$BW_ITEM_HOME_ENV' note failed — nothing installed"
    note_written=yes
    echo "  vault note '$BW_ITEM_HOME_ENV' updated"
  fi
  # Install exactly what the vault now holds — box == vault, always.
  installed="$(note_text "$hid")"
  [ "$installed" = "$new_env" ] || rollback "the vault note didn't read back as written"
  box_touched=yes
  printf '%s\n' "$installed" | on_box sudo -n /usr/local/sbin/lchat-env-install home >/dev/null \
    || rollback "installing /data/home.env failed"
  on_box sudo -n /usr/local/sbin/lchat-svc restart lchat-home || rollback "restarting lchat-home failed"
  echo "  lchat-home restarted — waiting for it to accept invites"
  i=0
  live=no
  while [ $i -lt 10 ]; do
    i=$((i + 1))
    sleep 3
    [ "$(probe)" = on ] && { live=yes; break; }
  done
  [ "$live" = yes ] || rollback "home did not come up accepting space invites on the new env"
  echo "ops spaceinvite: production home accepts space invites — mint one: ./deploy/ops spaceinvite mint \"Name\""
  echo "note: this opened operator SSH sessions — ledger why-entry: ops ledger \"…\""
  ;;

mint)
  own_terminal_or_die
  need curl; need jq; need go "the link is minted by home space-invite"
  case "$days" in ''|*[!0-9]*) die "--days must be a whole number of days (1–90)" ;; esac
  [ "$days" -ge 1 ] && [ "$days" -le 90 ] || die "--days must be 1–90"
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
      sh -c 'cd "$1" && exec go run ./home space-invite -days "$2" -origin "$3"' mint "$root" "$days" "$HOME_URL"
  fi
  ;;

""|-h|--help|help) usage ;;
*) usage ;;
esac
