#!/usr/bin/env bash
# 🤖 ops carloku ai — which model provider the bots app's sidecars use
# (docs/ai-providers.md).
#
#   ./deploy/ops carloku ai status                         read-only: provider, key names, what each sidecar logged
#   ./deploy/ops carloku ai probe  <provider> [--item <n>] OWN TERMINAL: the live provider test, key from Bitwarden
#   ./deploy/ops carloku ai switch <provider> [--apply] [--item <n>]   OWN TERMINAL: seal its key, then point the bots at it
#   ./deploy/ops carloku ai rollback [--apply]             LCHAT_AI_PROVIDER back to anthropic; no key touched
#
# WHERE. Every bot sidecar on Carloku, the hand-made ones and the ones cloud
# creates on an AI opt-in, reads the bots app's default settings bundle
# (eleven-bots; LCHAT_CARLOKU_BOTS_APP overrides). So the provider is one
# plain value there, LCHAT_AI_PROVIDER, and each provider's key is its own
# sealed value: ANTHROPIC_API_KEY, TENSORX_API_KEY. A sidecar sends a key only
# to its own provider, so both keys can sit in the bundle at once and a switch,
# or its rollback, changes LCHAT_AI_PROVIDER alone.
#
# ORDER. switch seals the key first and flips the provider second: a sidecar
# that restarts in between still runs the old provider with the old key. No key
# is ever on argv, printed, or written to disk (it rides stdin to `carlos
# secrets set` and env to the probe).
#
# PROBE first. `probe tensorx` runs TestLiveProvider (internal/bot/
# provider_live_test.go) from this checkout against the real provider: a reply,
# two tool loops, a stream, the addressed-classifier, and the replay check (two
# identical requests: are the replies and usage byte-identical, and how long
# each took). About ten calls. It logs shapes, usage and timings, never model
# text or the key. Nothing on Carloku is touched.
#
# KEYS. Bitwarden items: "TensorX Key" for tensorx. Anthropic's has no default
# name here; pass --item. The key is the item's password, else its first
# hidden field, else its notes.
#
# BEFORE moving real spaces: price the provider's models in cloud's
# LCHAT_CLOUD_AI_RATES (a model missing from it prices at zero, so the included
# AI allowance never runs out), and settle the open TensorX questions in
# docs/ai-providers.md § TensorX.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"

ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
BOTS_APP="${LCHAT_CARLOKU_BOTS_APP:-eleven-bots}"
CARLOS_BIN="${CARLOS:-carlos}"
carlos() { command "$CARLOS_BIN" "$@"; }
B=(--account "$ACCOUNT" --app "$BOTS_APP")

die() { echo "ops carloku ai: $*" >&2; exit 1; }
say() { echo "ops carloku ai: $*"; }
usage() { sed -n '5,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

verb="${1:-}"; [ $# -gt 0 ] && shift
PROVIDER="" APPLY="" ITEM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --item) ITEM="${2:-}"; [ -n "$ITEM" ] || die "--item needs a Bitwarden item name"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$PROVIDER" ] || die "one provider at a time"; PROVIDER="$1"; shift ;;
  esac
done
[ -n "$verb" ] || usage

# key_var <provider>: the sealed value that provider's key lives in — the same
# table as aiProviders.keyVar in internal/bot/provider.go.
key_var() {
  case "$1" in
    anthropic) echo ANTHROPIC_API_KEY ;;
    tensorx)   echo TENSORX_API_KEY ;;
    *) die "unknown provider '$1' (anthropic or tensorx; a custom endpoint is configured by hand: docs/ai-providers.md)" ;;
  esac
}
default_item() {
  case "$1" in
    tensorx) echo "TensorX Key" ;;
    *) echo "" ;;
  esac
}

own_terminal_or_die() {
  [ -n "${CARLOKU_AI_TEST:-}" ] && return 0
  [ -z "${CLAUDECODE:-}" ] || die "$verb is an own-terminal verb — refusing inside an agent shell (transcripts are public, and it reads a key)"
  { [ -t 0 ] && [ -t 2 ]; } || die "$verb needs a terminal (Bitwarden unlock)"
}

bw_ready() {
  local st
  st="$(bw_run 20 status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked) BW_SESSION="$(bw_unlock_session)" || die "Bitwarden unlock failed"; export BW_SESSION ;;
    *) die "bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" ;;
  esac
  bw_run 60 sync >/dev/null 2>&1 || say "  (bw sync failed — continuing on the local cache)"
}

# read_key <item>: the key into KEY (never printed). Exactly one item may
# carry the name, so a stale duplicate can't be the one that's used.
read_key() {
  local ids n
  bw_ready
  ids="$(bw_run 30 list items --search "$1" 2>/dev/null | jq -r --arg n "$1" '.[] | select(.name == $n) | .id' || true)"
  n="$(printf '%s\n' "$ids" | grep -c . || true)"
  [ "$n" -eq 1 ] || die "want exactly one Bitwarden item named '$1', found $n"
  KEY="$(bw_run 30 get item "$ids" 2>/dev/null | jq -r '
    [ .login.password?, ((.fields // []) | map(select(.type == 1)) | .[0].value?), .notes ]
    | map(select(. != null and . != "")) | .[0] // empty' | tr -d '\r\n')"
  [ -n "$KEY" ] || die "Bitwarden item '$1' has no password, hidden field or notes to use as the key"
}

item_for() {
  local item="${ITEM:-$(default_item "$1")}"
  [ -n "$item" ] || die "name the Bitwarden item holding the $1 key: --item <name>"
  printf '%s' "$item"
}

# The bundle's current state. Plain values are read; sealed ones by name only.
current_provider() {
  local p
  p="$(carlos env list "${B[@]}" </dev/null 2>/dev/null | awk '$1 == "LCHAT_AI_PROVIDER" {print $2}' | head -1)"
  echo "${p:-anthropic}"
}
sealed_has() { carlos secrets list "${B[@]}" </dev/null 2>/dev/null | awk '{print $1}' | grep -qxF "$1"; }

run() { if [ -n "$APPLY" ]; then "$@"; else printf '  would run:'; printf ' %q' "$@"; echo; fi; }

case "$verb" in
status)
  cur="$(current_provider)"
  say "$BOTS_APP (account $ACCOUNT): LCHAT_AI_PROVIDER=$cur"
  for p in anthropic tensorx; do
    k="$(key_var "$p")"
    if sealed_has "$k"; then echo "  $k sealed (name only read)"; else echo "  $k not set"; fi
  done
  sealed_has "$(key_var "$cur")" || say "  warning: the bots are on $cur without its key — they answer commands only"
  # Each sidecar logs its provider at start (internal/bot/cmd.go): names and URLs, never
  # the key. A sidecar that hasn't restarted since a switch still shows the old.
  for s in $(carlos sidecars ls -account "$ACCOUNT" -app "$BOTS_APP" </dev/null 2>/dev/null | awk 'NR>1 {print $1}'); do
    line="$(carlos sidecars logs -account "$ACCOUNT" -app "$BOTS_APP" "$s" </dev/null 2>/dev/null \
      | grep -E 'bot: (model provider|model replies off)' | tail -1 || true)"
    echo "  $s: ${line:-no provider line logged yet}"
  done
  ;;

probe)
  [ -n "$PROVIDER" ] || die "name the provider: probe <anthropic|tensorx>"
  k="$(key_var "$PROVIDER")"
  own_terminal_or_die
  read_key "$(item_for "$PROVIDER")"
  say "probing $PROVIDER from this checkout (TestLiveProvider; about ten calls, a few cents)"
  # The key reaches the test through its environment only. -vet=off: go test's
  # vet pass fails on unrelated format strings in internal/bot (pre-existing).
  # LCHAT_AI_BASE_URL/LCHAT_MODEL pass through from this shell if set, to probe
  # another model.
  set +e
  (cd "$root" && env "$k=$KEY" LCHAT_LIVE_AI_TEST=1 LCHAT_AI_PROVIDER="$PROVIDER" GOTOOLCHAIN=auto \
    ${CARLOKU_AI_GO:-go} test -vet=off -count=1 -timeout 10m -run '^TestLiveProvider$' -v ./internal/bot)
  status=$?
  set -e
  unset KEY
  [ "$status" -eq 0 ] && say "probe passed. Read the replay lines above before switching." || say "probe FAILED (exit $status)"
  exit "$status"
  ;;

switch|rollback)
  if [ "$verb" = rollback ]; then
    [ -z "$PROVIDER" ] || die "rollback takes no provider (it always returns to anthropic)"
    PROVIDER=anthropic
  fi
  [ -n "$PROVIDER" ] || die "name the provider: switch <anthropic|tensorx>"
  k="$(key_var "$PROVIDER")"
  cur="$(current_provider)"
  say "$BOTS_APP: LCHAT_AI_PROVIDER $cur → $PROVIDER"
  # A key already sealed is reused, so a rollback never needs Bitwarden.
  if sealed_has "$k" && [ -z "$ITEM" ]; then
    echo "  $k is already sealed — reusing it (--item <name> reseals it from Bitwarden)"
    need_key=""
  else
    echo "  $k: will be sealed from Bitwarden item '$(item_for "$PROVIDER")'"
    need_key=1
  fi
  if [ -z "$APPLY" ]; then
    [ -z "$need_key" ] || echo "  would run: printf <key from Bitwarden> | carlos secrets set ${B[*]} $k -"
    run carlos env set "${B[@]}" "LCHAT_AI_PROVIDER=$PROVIDER"
    echo "  (dry run — add --apply${need_key:+, in your own terminal})"
    exit 0
  fi
  if [ -n "$need_key" ]; then
    own_terminal_or_die
    read_key "$(item_for "$PROVIDER")"
    printf '%s' "$KEY" | carlos secrets set "${B[@]}" "$k" - >/dev/null || { unset KEY; die "sealing $k failed — nothing switched"; }
    unset KEY
    echo "  $k sealed"
  fi
  carlos env set "${B[@]}" "LCHAT_AI_PROVIDER=$PROVIDER" >/dev/null || die "setting LCHAT_AI_PROVIDER failed — the bots stay on $cur"
  say "LCHAT_AI_PROVIDER=$PROVIDER. Sidecars pick it up as they restart on the config change; check with: ./deploy/ops carloku ai status"
  [ "$PROVIDER" = anthropic ] || say "rollback: ./deploy/ops carloku ai rollback --apply"
  ;;

*) usage ;;
esac
