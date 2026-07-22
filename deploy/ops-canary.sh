#!/usr/bin/env sh
# 🤖 ops canary — per-session test instances (CLAUDE.md § Per-session canaries),
# with the rules that used to live only in prose encoded as behaviour:
#
#   ./deploy/ops canary create  <slug>    # test-<slug>.11ch.at, flagged --canary
#   ./deploy/ops canary deploy  <slug>    # build THIS branch -> stage -> deploy --pin
#   ./deploy/ops canary destroy <slug>    # reset (archive DB) + remove --stop
#   ./deploy/ops canary list              # every canary + pinned row on the box
#
# The rules, and where each is enforced:
#   - Canaries are test-<slug> on the wildcard domain — no DNS step, no cert
#     wait, visually distinct from real member spaces (this script only ever
#     forms test-<slug>.<domain> hostnames).
#   - Creation passes --canary: the registry flag is a DELIBERATE signal, never
#     inferred from the hostname — it is what lets `lchat reset` wipe the DB at
#     destroy time while refusing to touch any real instance.
#   - Deploys always --pin. An unpinned canary is moved onto the channel build
#     by the hourly auto-updater — out from under the session, silently.
#   - Destroy wipes the data. `lchat remove` deliberately leaves /data behind
#     (right for real instances, wrong for a canary), and the hardened sudoers
#     allowlist has no `rm` — so the encoded path is `lchat reset` (archives
#     the DB to /data/trash, canary-gated) then `remove --stop` (which also
#     disables any bot/hooks sidecar units).
#   - Admin tokens for canaries are stored NOWHERE (not 1Password) on purpose:
#     everything about a canary dies with its session.
#   - Fleet-wide operations skip AUTO=pinned rows — each is someone's live
#     canary. `list` shows them so a sweep can check first.
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# The box canaries live on — an ssh alias; user/hostname come from
# ~/.ssh/config (box specifics in CLAUDE.local.md). Canaries live on the DEV
# MESH by default (Paul, 2026-07-22): throwaway test instances don't belong on
# the box real members live on, and they'd eat its instance cap. Helsinki is
# the dev default because build-linux.sh emits amd64 (Dublin is arm64). Alias
# to add once per machine:
#   Host elevendev-fi
#     HostName 157.180.123.183
#     User root
#     IdentityFile ~/.ssh/eleven-dev-box
# Prod (LCHAT_CANARY_BOX=elevenbox LCHAT_CANARY_DOMAIN=11ch.at) is the
# deliberate exception, not the default.
# NB dev has no wildcard cert BY DESIGN (the DNSimple token never goes on a
# dev box), so each dev canary host burns one per-host HTTP-01 cert from the
# shared 50/week 11ch.at LE budget — fine at canary cadence, not for bursts.
BOX="${LCHAT_CANARY_BOX:-elevendev-fi}"
DOMAIN="${LCHAT_CANARY_DOMAIN:-fi.dev.11ch.at}"
LCHAT=/opt/lchat/lchat

usage() {
  echo "usage: ops canary create|deploy|destroy <slug> | ops canary list" >&2
  echo "  slug: lowercase letters/digits/hyphens — your branch or feature name" >&2
  exit 2
}

cmd="${1:-}"; slug="${2:-}"

host_for() {
  # Everything below derives the hostname from here, so this script is
  # structurally incapable of touching a non-test- host.
  case "$1" in
    *[!a-z0-9-]*|-*|"") echo "ops canary: bad slug '$1' (lowercase letters/digits/hyphens)" >&2; exit 2 ;;
  esac
  echo "test-$1.$DOMAIN"
}

case "$cmd" in

create)
  host="$(host_for "$slug")"
  echo "ops canary: creating $host on $BOX (flagged --canary)"
  ssh "$BOX" "sudo -n $LCHAT add-instance --canary '$host'"
  cat <<EOF

Canary up. The admin/setup link above is stored nowhere else — canary tokens
deliberately die with the session (don't vault them).
  next:      ./deploy/ops canary deploy $slug     # put THIS branch's build on it
  tear down: ./deploy/ops canary destroy $slug    # when the work merges
EOF
  ;;

deploy)
  host="$(host_for "$slug")"
  ver="$(git -C "$root" rev-parse --short HEAD)"
  if ! git -C "$root" diff --quiet || ! git -C "$root" diff --cached --quiet; then
    ver="${ver}-dirty"
    echo "ops canary: working tree has uncommitted changes — building anyway ($ver)" >&2
  fi

  echo "ops canary: building $ver for linux/amd64"
  out="$(mktemp -t lchat-canary.XXXXXX)"
  trap 'rm -f "$out"' EXIT
  cd "$root"   # build-linux.sh compiles the package at the current directory
  OUT="$out" "$here/build-linux.sh" "$ver"

  # A per-slug upload name so parallel sessions' uploads never trample each
  # other in the shared incoming dir (a fixed name is a race).
  up="/opt/lchat/incoming/lchat-upload-$slug"
  ssh "$BOX" 'mkdir -p /opt/lchat/incoming'
  scp -q "$out" "$BOX:$up"
  staged="$(ssh "$BOX" "sudo -n $LCHAT stage -file '$up' && rm -f '$up'")"
  echo "  $staged"
  staged_ver="$(echo "$staged" | awk '{print $2}')"
  [ "$staged_ver" = "$ver" ] || {
    echo "ops canary: staged '$staged_ver' != built '$ver' — aborting" >&2; exit 1; }

  # --pin is not optional: without it the hourly auto-updater moves the canary
  # back onto its channel build, out from under the session. deploy itself
  # health-checks /api/version and auto-rolls back a bad build.
  ssh "$BOX" "sudo -n $LCHAT deploy '$host' --version '$ver' --pin"
  cat <<EOF

$host is running $ver (pinned — the auto-updater will leave it alone).
  iterate:   commit, then ./deploy/ops canary deploy $slug
  step back: ssh $BOX sudo -n $LCHAT rollback $host
EOF
  ;;

destroy)
  host="$(host_for "$slug")"
  echo "ops canary: destroying $host on $BOX"
  # reset first (it needs the registry row remove deletes): archives the DB +
  # blobs to /data/trash — canary-gated, so a host that was never flagged
  # --canary refuses here rather than wiping. That refusal is the safety
  # model working; flag it by hand only if it is genuinely a throwaway.
  ssh "$BOX" "sudo -n $LCHAT reset '$host' --yes" || {
    echo "ops canary: reset refused — if $host is genuinely a throwaway, flag it:" >&2
    echo "  ssh $BOX sudo -n $LCHAT canary $host --on   # then re-run destroy" >&2
    exit 1
  }
  # remove --stop: drops the route (and in.<host>), stops + disables the
  # instance unit and any bot/hooks sidecar units.
  ssh "$BOX" "sudo -n $LCHAT remove '$host' --stop"
  cat <<EOF

$host destroyed. Its DB is archived in /data/trash (the reaper's trash purge
deletes it for good); the leftover env file is harmless and is overwritten if
the slug is ever recreated.
Remember the session's why-entry if you haven't yet: ./deploy/ops ledger "..."
EOF
  ;;

list)
  echo "canaries + pinned rows on $BOX (a pinned row is someone's live canary —"
  echo "fleet-wide operations must leave it alone):"
  echo
  ssh "$BOX" "sudo -n $LCHAT instances" | awk 'NR==1 || /test-|canary/'
  echo
  ssh "$BOX" "sudo -n $LCHAT update status" | awk 'NR==1 || /pinned/'
  ;;

*) usage ;;
esac
