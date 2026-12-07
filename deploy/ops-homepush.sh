#!/usr/bin/env sh
# 🤖 ops homepush — approval pushes for the home server (#1569): the
# "A device wants to open your spaces" ping to a person's other devices.
#
#   ./deploy/ops homepush status                   # read-only: is it on? is the relay ready?
#   ./deploy/ops homepush configure [--dev] [--rotate] [--rotate-vapid]
#                                                   # OWN TERMINAL ONLY (Bitwarden unlock)
#   ./deploy/ops homepush verify [--dev]            # did the last restart bring both transports up?
#
# Home sends two kinds of approval push, each switched on by a PAIR of env
# lines (home refuses to boot on a half-set pair):
#   iPhone   — through the central APNs relay: LCHAT_PUSH_RELAY_URL +
#              LCHAT_PUSH_RELAY_TOKEN (home's own relay token, minted with the
#              relay's admin API under the label "home"; "home.dev" for the
#              dev home — separate, so either can be revoked alone).
#   browsers — Web Push signed with home's VAPID pair:
#              LCHAT_HOME_VAPID_PUBLIC_KEY + LCHAT_HOME_VAPID_PRIVATE_KEY
#              (minted by `home -gen-vapid`). LCHAT_HOME_VAPID_SUBJECT is
#              optional and never touched here.
#
# What this encodes that prose used to carry:
#   - The RELAY must run a build with #1569 before home is configured: an older
#     relay turns the approval ping into an empty "New message" banner. The
#     relay and home both run on Carloku (apps eleven-push, eleven-home); the
#     relay's public /healthz names its build, and every verb here checks
#     that build contains #1569 and refuses `configure` until it does.
#   - Production values live in the Bitwarden "home.env" note — home's whole
#     env (deploy/vault-items.sh). New lines are MERGED into the note, the
#     note is written FIRST, and home's Carloku bundle is then written from
#     what the vault returns by `ops carloku service env home --apply` (the
#     one verb that knows which keys are sealed), then home is restarted
#     (`carlos restart`). The relay admin token comes from the "push.env"
#     note.
#   - The dev home (Dublin only — Helsinki runs no home) keeps the dev
#     convention: its env lives on the box only, never vaulted (dev secrets
#     die with the box, like `ops dev rebuild`'s). Dublin has full sudo, so the
#     merge happens on the box as root, values arriving on ssh's stdin.
#     After a `dev rebuild` (which rewrites /data/home.env), just re-run
#     `configure --dev`: it mints afresh and revokes the stale token.
#   - Idempotent: values already present are reused, never re-minted, unless
#     --rotate (relay token) / --rotate-vapid (VAPID pair — this breaks every
#     browser's existing subscription; people turn notifications on again).
#     A configure that minted something revokes the label's OLDER relay
#     tokens only after home is confirmed up on the new one.
#   - Never a half-applied change: if home doesn't come up on the new env,
#     the vault note AND home's bundle go back to the previous content (keys
#     this run added are unset, since the bundle verb only sets) and the
#     just-minted token is revoked.
#   - No secret is ever printed, put on a command line, or written to local
#     disk: values live in shell variables and move through pipes into
#     builtins (printf), curl's config-on-stdin (-K -), jq's env.*, bw's
#     stdin, `carlos secrets set`'s stdin (inside the bundle verb), and ssh's
#     stdin (dev). Output is variable NAMES and yes/no only.
#   - configure refuses to run without a terminal or inside an agent shell
#     (CLAUDECODE): the Bitwarden unlock and the values belong in the
#     operator's own terminal, and agent transcripts are public.
#     (LCHAT_HOMEPUSH_TEST lifts that guard for test/ops-homepush.test.mjs,
#     which drives the verb against stub bw/ssh/curl/go — nothing real.)
#
# Production needs no SSH. The dev verbs SSH to the Dublin box, and that
# session incurs a why-entry in the public access ledger: `ops ledger "…"`.
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

RELAY_URL="${LCHAT_HOMEPUSH_RELAY_URL:-https://push.elevenmessenger.com}"
PROD_HOME_URL="${LCHAT_HOMEPUSH_HOME_URL:-https://home.elevenmessenger.com}"
DEV_HOME_URL="${LCHAT_HOMEPUSH_DEV_HOME_URL:-https://home.dev.elevenmessenger.com}"
# Production home runs on Carloku: app eleven-home, config bundle "home".
CARLOKU_ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
HOME_APP=eleven-home
HOME_BUNDLE=home
# The verb that writes home's bundle from the note (overridable for tests).
SERVICE_SH="${LCHAT_HOMEPUSH_SERVICE_SH:-$here/ops-carloku-service.sh}"
# The Dublin dev box — same defaults as ops-dev.sh.
BOX_IE="${LCHAT_DEV_BOX_IE:-ubuntu@54.154.95.205}"
KEY_IE="$HOME/.ssh/eleven-dev-box"
# The merge commit of #1569 (approval pushes). A relay build that doesn't
# contain it answers {"approval":true} with an empty "New message" push.
MIN_COMMIT=26089423

RELAY_KEYS='LCHAT_PUSH_RELAY_URL|LCHAT_PUSH_RELAY_TOKEN'
VAPID_KEYS='LCHAT_HOME_VAPID_PUBLIC_KEY|LCHAT_HOME_VAPID_PRIVATE_KEY'

say() { printf '%s\n' "$*" >&2; }
die() { say "ops homepush: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required${2:+ ($2)}"; }

usage() {
  cat >&2 <<'EOF'
usage: ops homepush status
       ops homepush configure [--dev] [--rotate] [--rotate-vapid]   (own terminal only)
       ops homepush verify [--dev]

  status     read-only: production + dev home (iPhone/browser pushes on or off,
             from home's public /api/push/config) and whether the push relay's
             build (its public /healthz) includes #1569.
  configure  mint home's relay token + VAPID pair (only what's missing),
             merge them into home's env, restart home, verify. Production:
             the Bitwarden "home.env" note, then home's Carloku bundle.
             --dev: the Dublin dev home, on-box. --rotate re-mints the relay token;
             --rotate-vapid re-mints the VAPID pair (breaks browser
             subscriptions until people turn notifications on again).
  verify     the running home reports both transports on (--dev: and its
             log has both "approval pushes …" lines).

Order: the relay on a build with #1569 first, then configure.
EOF
  exit 2
}

# --- arguments ------------------------------------------------------------
cmd="${1:-}"
[ $# -gt 0 ] && shift
target=prod
rotate_relay=no
rotate_vapid=no
while [ $# -gt 0 ]; do
  case "$1" in
    --dev)
      target=dev
      case "${2:-}" in
        ie) shift ;;
        fi) die "the dev home runs only on Dublin (ie) — Helsinki has no home" ;;
      esac ;;
    --rotate) rotate_relay=yes ;;
    --rotate-vapid) rotate_vapid=yes ;;
    --no-ssh) ;; # accepted for old habits: status no longer uses SSH
    -h|--help) usage ;;
    *) say "ops homepush: unknown argument $1"; usage ;;
  esac
  shift
done

# --- the target home --------------------------------------------------------
label_for() { if [ "$1" = dev ]; then echo home.dev; else echo home; fi; }
url_for() { if [ "$1" = dev ]; then echo "$DEV_HOME_URL"; else echo "$PROD_HOME_URL"; fi; }

# on_box dev <remote command> — run one command on the Dublin dev box (the
# shared ubuntu account, full sudo). Production home has no box: it's on
# Carloku, reached only through carlos.
on_box() {
  [ "$1" = dev ] || die "internal: production home has no box (it runs on Carloku)"
  shift
  if [ -f "$KEY_IE" ]; then ssh -i "$KEY_IE" -o ConnectTimeout=10 -o BatchMode=yes "$BOX_IE" "$@"
  else ssh -o ConnectTimeout=10 -o BatchMode=yes "$BOX_IE" "$@"; fi
}

# write_bundle — production home's Carloku bundle from the note, then a
# restart of the routes that read it (a bundle change reaches nothing until
# they cycle).
write_bundle() {
  "$SERVICE_SH" env home --apply >&2 \
    && carlos restart --account "$CARLOKU_ACCOUNT" --app "$HOME_APP" --environment "$HOME_BUNDLE" \
      --message "ops homepush: approval-push env" --no-prompt >&2
}

# push_config <home-url> — what the RUNNING home offers, from its public
# endpoint (a feature flag + a public key; nothing secret). Prints
# "<apns> <web>" as on/off words, or "absent" for a home that predates #1569,
# or "unreachable".
push_config() {
  body="$(curl -sS --max-time 15 -w '\n%{http_code}' "$1/api/push/config" 2>/dev/null)" || { echo unreachable; return; }
  code="$(printf '%s\n' "$body" | tail -1)"
  case "$code" in
    200) ;;
    404) echo absent; return ;;
    *) echo unreachable; return ;;
  esac
  printf '%s\n' "$body" | sed '$d' | jq -r '
    (if .apns == true then "on" else "off" end) + " " +
    (if (.web_key // "") != "" then "on" else "off" end)' 2>/dev/null || echo unreachable
}

# relay_version — the relay's build, from its public /healthz ("ok <sha>").
# Prints the commit, or "unreachable" / "unrecognised" (a build stamped with
# something that isn't a commit).
relay_version() {
  body="$(curl -fsS --max-time 15 "$RELAY_URL/healthz" 2>/dev/null)" || { echo unreachable; return; }
  ver="$(printf '%s' "$body" | sed -n 's/^ok \([0-9a-f]\{7,40\}\)$/\1/p')"
  echo "${ver:-unrecognised}"
}

# has_min_commit <version> — does that release contain #1569?
has_min_commit() {
  case "$1" in unreachable|unrecognised|"") return 1 ;; esac
  git -C "$root" cat-file -e "$1^{commit}" 2>/dev/null \
    || git -C "$root" fetch -q origin main 2>/dev/null || true
  git -C "$root" merge-base --is-ancestor "$MIN_COMMIT" "$1" 2>/dev/null
}

relay_ready_or_die() {
  ver="$(relay_version)"
  if has_min_commit "$ver"; then
    say "  relay: build $ver includes approval pushes (#1569)"
    return 0
  fi
  say "ops homepush: the push relay is not ready (build: $ver) — an older relay turns"
  say "  approval pings into empty \"New message\" pushes. Deploy it first:"
  say "    ./deploy/ops carloku deploy push   # from a main that contains #1569"
  say "  then re-run: ./deploy/ops homepush status"
  exit 1
}

# journal_report <prod|dev> — the current lchat-home process's own log lines
# (this invocation only, so an old boot's lines can't pass for this one).
# Prints the two "approval pushes …" lines, plus counts of boot refusals and
# send errors. Home logs no secrets; only matched lines are shown anyway.
journal_report() {
  sudo=""
  [ "$1" = dev ] && sudo="sudo "
  on_box "$1" "id=\$(systemctl show -p InvocationID --value lchat-home); [ -n \"\$id\" ] && ${sudo}journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID=\"\$id\"" 2>/dev/null \
    | grep -E 'approval pushes to the iPhone app via|approval pushes to browsers \(Web Push\) on|need BOTH|approval push\[' || true
}

# verify_target <prod|dev> — poll until both transports are on at the public
# endpoint. Production (Carloku) has only that to go on, so it waits up to
# ~60s for the restarted routes; dev also wants the unit active and both log
# lines in this invocation (~30s).
verify_target() {
  t="$1"; url="$(url_for "$t")"
  if [ "$t" = prod ]; then
    i=0
    while [ $i -lt 20 ]; do
      i=$((i + 1))
      sleep 3
      [ "$(push_config "$url")" = "on on" ] && return 0
    done
    return 1
  fi
  i=0
  while [ $i -lt 10 ]; do
    i=$((i + 1))
    sleep 3
    on_box "$t" 'systemctl is-active --quiet lchat-home' 2>/dev/null || continue
    log="$(journal_report "$t")"
    printf '%s\n' "$log" | grep -q 'approval pushes to the iPhone app via' || continue
    printf '%s\n' "$log" | grep -q 'approval pushes to browsers (Web Push) on' || continue
    [ "$(push_config "$url")" = "on on" ] || continue
    printf '%s\n' "$log" | grep -E 'approval pushes to' | sed 's/^/    home: /'
    n="$(printf '%s\n' "$log" | grep -c 'approval push\[' || true)"
    [ "$n" = 0 ] || say "  note: $n approval-push send error line(s) in this run's log"
    return 0
  done
  return 1
}

# --- secrets plumbing (configure only) --------------------------------------
own_terminal_or_die() {
  if [ -n "${CLAUDECODE:-}" ] && [ -z "${LCHAT_HOMEPUSH_TEST:-}" ]; then
    die "configure is an own-terminal verb — refusing inside an agent shell (transcripts are public). Run it in your own terminal."
  fi
  if { [ ! -t 0 ] || [ ! -t 2 ]; } && [ -z "${LCHAT_HOMEPUSH_TEST:-}" ]; then
    die "configure needs a terminal (Bitwarden unlock) — run it in your own terminal."
  fi
}

bw_done=no
bw_ready_or_die() {
  [ "$bw_done" = no ] || return 0
  bw_done=yes
  need bw "brew install bitwarden-cli"
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked)
      BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"
      export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  # A note edited in another client is invisible to bw's local cache until a
  # sync — and this verb's whole job is to read-modify-write a note.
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
    *) die "$n Bitwarden items are named '$1' — trash the stale copy in the vault first (an ambiguous fetch once installed an empty env)" ;;
  esac
}

note_text() { bw_run 30 get item "$1" 2>/dev/null | jq -r '.notes // ""'; }

# has_both <names, one per line> <KEY1|KEY2> — both keys are in the list.
has_both() {
  for k in $(printf '%s' "$2" | tr '|' ' '); do
    printf '%s\n' "$1" | grep -qx "$k" || return 1
  done
}

# env_value <env text> <KEY> — the value of KEY (first occurrence, quotes off).
env_value() {
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# relay_api <admin-token> <curl args...> — the relay admin API with the bearer
# header fed through curl's config-on-stdin, so the token never rides argv.
relay_api() {
  _tok="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$_tok" \
    | curl -fsS --max-time 30 -K - "$@"
}

minted_id=""
relay_admin=""
mint_relay_token() {  # sets new_relay_token + minted_id
  bw_ready_or_die
  label="$(label_for "$target")"
  pid="$(note_id "$BW_ITEM_PUSH_ENV")"
  relay_admin="$(env_value "$(note_text "$pid")" LCHAT_ADMIN_TOKEN)"
  [ -n "$relay_admin" ] || die "the '$BW_ITEM_PUSH_ENV' note has no LCHAT_ADMIN_TOKEN line (vault contract: deploy/vault-items.sh)"
  resp="$(relay_api "$relay_admin" -X POST -H 'Content-Type: application/json' \
    -d "{\"label\":\"$label\"}" "$RELAY_URL/api/admin/tokens")" \
    || die "minting a relay token failed — is the '$BW_ITEM_PUSH_ENV' note's admin token current?"
  new_relay_token="$(printf '%s' "$resp" | jq -r '.token // empty')"
  minted_id="$(printf '%s' "$resp" | jq -r '.id // empty')"
  [ -n "$new_relay_token" ] && [ -n "$minted_id" ] || die "the relay's mint answer had no token"
  say "  minted relay token id $minted_id (label $label)"
}

revoke_ids() {  # revoke_ids <id...>
  for rid in "$@"; do
    relay_api "$relay_admin" -X DELETE "$RELAY_URL/api/admin/tokens/$rid" >/dev/null \
      && say "  revoked relay token id $rid" \
      || say "  could NOT revoke relay token id $rid — revoke it by hand with the admin API"
  done
}

# After a confirmed switch: the label's other tokens are superseded.
revoke_superseded() {
  [ -n "$minted_id" ] || return 0
  label="$(label_for "$target")"
  old="$(relay_api "$relay_admin" "$RELAY_URL/api/admin/tokens" \
    | jq -r --arg l "$label" --arg keep "$minted_id" \
      '(.tokens // .)[] | select(.label == $l and .id != $keep) | .id' 2>/dev/null || true)"
  # shellcheck disable=SC2086 # ids are opaque word-safe strings from the relay
  [ -z "$old" ] || revoke_ids $old
}

gen_vapid() {  # sets new_vapid (two env lines)
  need go "the VAPID pair is minted by home -gen-vapid"
  new_vapid="$(cd "$root" && GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" go run ./home -gen-vapid)" \
    || die "home -gen-vapid failed"
  printf '%s\n' "$new_vapid" | grep -Eq '^LCHAT_HOME_VAPID_PUBLIC_KEY=.+' \
    && printf '%s\n' "$new_vapid" | grep -Eq '^LCHAT_HOME_VAPID_PRIVATE_KEY=.+' \
    || die "home -gen-vapid printed something unexpected"
  say "  minted a new VAPID pair"
}

# merge_env <env text> <drop KEY regex> <new lines> — drop the keys being
# replaced, keep every other line exactly as it was, append the new lines.
merge_env() {
  if [ -n "$2" ]; then printf '%s\n' "$1" | grep -v -E "^($2)=" || true
  else printf '%s\n' "$1"; fi
  [ -z "$3" ] || printf '%s\n' "$3"
}

# --- verbs -------------------------------------------------------------------
case "$cmd" in

status)
  need curl; need jq
  for t in prod dev; do
    url="$(url_for "$t")"
    case "$(push_config "$url")" in
      "on on")  echo "$t home ($url): iPhone pushes on, browser pushes on" ;;
      "on off") echo "$t home ($url): iPhone pushes on, browser pushes OFF (no VAPID pair)" ;;
      "off on") echo "$t home ($url): iPhone pushes OFF (no relay token), browser pushes on" ;;
      "off off") echo "$t home ($url): approval pushes OFF (no relay token, no VAPID pair) — devices poll" ;;
      absent)   echo "$t home ($url): build predates approval pushes (#1569) — deploy home first" ;;
      *)        echo "$t home ($url): unreachable" ;;
    esac
  done
  ver="$(relay_version)"
  if has_min_commit "$ver"; then echo "relay ($RELAY_URL): build $ver — includes approval pushes (#1569)"
  else echo "relay ($RELAY_URL): build $ver — NOT ready for approval pushes; ops carloku deploy push first"; fi
  ;;

verify)
  need curl; need jq
  if verify_target "$target"; then
    echo "$target home: approval pushes live (iPhone via the relay, browsers via Web Push)"
  else
    say "ops homepush: $target home is not reporting both transports live."
    if [ "$target" = dev ]; then
      say "  this run's log:"
      journal_report "$target" | sed 's/^/    /' >&2
    else
      say "  its log: carlos logs --account $CARLOKU_ACCOUNT --app $HOME_APP"
    fi
    say "  state: $(push_config "$(url_for "$target")") (iPhone browser) at $(url_for "$target")/api/push/config"
    exit 1
  fi
  [ "$target" = prod ] || echo "note: this opened an operator SSH session — ledger why-entry: ops ledger \"…\""
  ;;

configure)
  own_terminal_or_die
  need curl; need jq; need perl
  if [ "$target" = dev ]; then need ssh
  else need carlos "brew install carlosframework/tap/carlos, or ~/bin/carlos"; fi
  echo "ops homepush: configuring the $target home ($(url_for "$target"))"
  relay_ready_or_die
  # Home itself must be a #1569 build, or the restart can't bring pushes up.
  if [ "$(push_config "$(url_for "$target")")" = absent ]; then
    if [ "$target" = dev ]; then die "the dev home predates approval pushes — first: ./deploy/ops dev deploy --home (from main)"
    else die "home predates approval pushes — deploy it first: ./deploy/ops carloku deploy home"; fi
  fi
  # Production reads home's env from the vault; the dev home only needs the
  # vault when it mints a relay token (the admin token lives in push.env).
  [ "$target" = dev ] || bw_ready_or_die

  # 1. What's already there — names only, never values.
  if [ "$target" = prod ]; then
    hid="$(note_id "$BW_ITEM_HOME_ENV")"
    old_env="$(note_text "$hid")"
    # A note missing home's RP origin isn't home's env (or is a truncated
    # copy); installing from it would orphan every passkey. Refuse.
    printf '%s\n' "$old_env" | grep -Eq '^LCHAT_HOME_ORIGIN=.+' \
      || die "the '$BW_ITEM_HOME_ENV' note has no LCHAT_HOME_ORIGIN line — refusing to install from it"
    have="$(printf '%s\n' "$old_env" | sed -n 's/^\([A-Z0-9_]*\)=.\{1,\}$/\1/p')"
  else
    have="$(on_box dev "sudo awk -F= '/^($RELAY_KEYS|$VAPID_KEYS)=./ {print \$1}' /data/home.env")" \
      || die "couldn't read the dev home's env names on $BOX_IE"
  fi
  has_relay=no; has_vapid=no
  has_both "$have" "$RELAY_KEYS" && has_relay=yes
  has_both "$have" "$VAPID_KEYS" && has_vapid=yes
  echo "  env has: relay pair=$has_relay, VAPID pair=$has_vapid"

  mint_r=no; mint_v=no
  { [ "$has_relay" = no ] || [ "$rotate_relay" = yes ]; } && mint_r=yes
  { [ "$has_vapid" = no ] || [ "$rotate_vapid" = yes ]; } && mint_v=yes

  if [ "$mint_r" = no ] && [ "$mint_v" = no ]; then
    if [ "$(push_config "$(url_for "$target")")" = "on on" ]; then
      echo "ops homepush: already configured and live — nothing to do (--rotate / --rotate-vapid to re-mint)"
      exit 0
    fi
    [ "$target" = prod ] || die "the dev env has both pairs but home doesn't report them — is its binary current? (ops dev deploy --home)"
    echo "  the vault has both pairs but home doesn't report them live — reinstalling from the vault"
  fi

  # 2. Mint only what's missing (or asked to rotate).
  #    VAPID first: it has no outside side effects, so a failure there can't
  #    strand a freshly minted relay token.
  drop=""; add=""
  if [ "$mint_v" = yes ]; then
    [ "$rotate_vapid" = yes ] && say "  rotating VAPID: browsers' existing subscriptions stop; people turn notifications on again"
    gen_vapid
    drop="$VAPID_KEYS"
    add="$new_vapid"
  fi
  if [ "$mint_r" = yes ]; then
    mint_relay_token
    drop="${drop:+$drop|}$RELAY_KEYS"
    add="${add:+$add
}LCHAT_PUSH_RELAY_URL=$RELAY_URL
LCHAT_PUSH_RELAY_TOKEN=$new_relay_token"
  fi

  # On any failure from here, put everything back the way it was.
  # rollback <why>. The note goes back first: production's bundle is then
  # rewritten FROM it. The box/bundle is only restored if it was touched.
  box_touched=no
  rollback() {
    say "ops homepush: $1 — rolling back"
    if [ "${note_written:-no}" = yes ]; then
      bw_run 30 get item "$hid" | OPS_NOTES="$old_env" jq '.notes = env.OPS_NOTES' \
        | bw encode | bw_run_stdin 60 edit item "$hid" >/dev/null \
        && say "  vault note restored" || say "  COULD NOT restore the '$BW_ITEM_HOME_ENV' note — restore its previous content by hand"
    fi
    if [ "$box_touched" = no ]; then :
    elif [ "$target" = prod ]; then
      # The bundle verb only SETS keys, so a pair this run added is unset by
      # hand (each half where it lives: public → env, sealed → secrets); a
      # rotated value goes back to the note's old one.
      C="--account $CARLOKU_ACCOUNT --app $HOME_APP --environment $HOME_BUNDLE"
      if [ "$has_relay" = no ]; then
        # shellcheck disable=SC2086 # C is word-split on purpose
        carlos env unset $C LCHAT_PUSH_RELAY_URL >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        carlos secrets unset $C LCHAT_PUSH_RELAY_TOKEN >/dev/null 2>&1 || true
      fi
      if [ "$has_vapid" = no ]; then
        # shellcheck disable=SC2086
        carlos env unset $C LCHAT_HOME_VAPID_PUBLIC_KEY >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        carlos secrets unset $C LCHAT_HOME_VAPID_PRIVATE_KEY >/dev/null 2>&1 || true
      fi
      write_bundle && say "  home's bundle restored and restarted" \
        || say "  COULD NOT restore home's bundle — run: ./deploy/ops carloku service env home --apply"
    else
      on_box dev "sudo sh -c 'mv /data/home.env.homepush-prev /data/home.env && systemctl restart lchat-home'" \
        && say "  dev env restored, lchat-home restarted" || say "  COULD NOT restore the dev env (/data/home.env.homepush-prev)"
    fi
    [ -z "$minted_id" ] || revoke_ids "$minted_id"
    exit 1
  }

  # 3. Write + install + restart.
  if [ "$target" = prod ]; then
    new_env="$old_env"
    if [ -n "$add" ]; then
      new_env="$(merge_env "$old_env" "$drop" "$add")"
      # Vault FIRST: it is the only readable copy of /data/home.env.
      bw_run 30 get item "$hid" | OPS_NOTES="$new_env" jq '.notes = env.OPS_NOTES' \
        | bw encode | bw_run_stdin 60 edit item "$hid" >/dev/null \
        || { [ -z "$minted_id" ] || revoke_ids "$minted_id"; die "writing the '$BW_ITEM_HOME_ENV' note failed — nothing installed"; }
      note_written=yes
      echo "  vault note '$BW_ITEM_HOME_ENV' updated"
    fi
    # The bundle is written from what the vault now holds — bundle == vault.
    installed="$(note_text "$hid")"
    [ "$installed" = "$new_env" ] || rollback "the vault note didn't read back as written"
    box_touched=yes
    write_bundle || rollback "writing home's Carloku bundle or restarting it failed"
  else
    merge_script='set -eu
f=/data/home.env
new=$(cat)
[ -n "$new" ] || { echo "homepush: no lines on stdin" >&2; exit 1; }
umask 077
cp -p "$f" "$f.homepush-prev"
t=$(mktemp /data/.envtmp.XXXXXX)
{ grep -v -E "^($1)=" "$f" || true; printf "%s\n" "$new"; } > "$t"
chown --reference="$f" "$t"
chmod 600 "$t"
mv "$t" "$f"'
    box_touched=yes
    printf '%s\n' "$add" | on_box dev "sudo sh -c '$merge_script' homepush '$drop'" \
      || rollback "merging into the dev /data/home.env failed"
    on_box dev 'sudo systemctl restart lchat-home' || rollback "restarting lchat-home failed"
  fi
  echo "  home restarted — waiting for both transports"

  # 4. Confirm, then retire superseded tokens.
  verify_target "$target" || rollback "home did not come up with both transports on the new env"
  [ "$target" = dev ] && on_box dev 'sudo rm -f /data/home.env.homepush-prev' || true
  revoke_superseded
  echo "ops homepush: $target home — approval pushes live (iPhone via the relay, browsers via Web Push)"
  [ "$target" = prod ] || echo "note: this opened operator SSH sessions — ledger why-entry: ops ledger \"…\""
  ;;

""|-h|--help|help) usage ;;
*) usage ;;
esac
