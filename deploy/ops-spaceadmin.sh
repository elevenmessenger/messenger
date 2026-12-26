#!/usr/bin/env bash
# 🤖 ops spaceadmin — give a space that has no admin its first one.
#
#   ./deploy/ops spaceadmin link <host>            # dry run: says what it would do
#   ./deploy/ops spaceadmin link <host> --apply    # OWN TERMINAL ONLY — prints one link
#
# The person who should be the admin is already in the space. They open the
# link in a browser that's signed in to it, press Accept, and are made an admin
# on the account they have. A space that has an admin doesn't need this: they
# make someone else one in Admin, under People, and this refuses.
#
# What this encodes that prose would otherwise carry:
#   - The space's admin token stays where it is. The space itself registers the
#     link (`carlos run`, which gives a command the space's own settings).
#   - The link is made here and printed here. The space is told only the
#     invite's id and a hash, neither of which opens anything, because the
#     platform keeps a command's arguments in its audit log and its output for
#     a while (internal/setupinvite/admininvite.go has both halves).
#   - Nothing restarts, and no setting changes. The link works once, for a day.
#     An unused one makes nobody an admin.
#   - --apply refuses without a terminal or inside an agent shell: whoever
#     holds the link can become the admin, and agent transcripts are public.
#     (LCHAT_SPACEADMIN_TEST lifts that for test/ops-spaceadmin.test.mjs.)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
ACCOUNT="${CARLOKU_ACCOUNT:-eleven}"
APP="${LCHAT_SPACEADMIN_APP:-eleven}"
CARLOS_BIN="${CARLOS:-carlos}"

die() { echo "ops spaceadmin: $*" >&2; exit 1; }
usage() { sed -n '4,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[ "${1:-}" = link ] || usage
shift
HOST="" APPLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    -*) usage ;;
    *) [ -z "$HOST" ] || usage; HOST="$1"; shift ;;
  esac
done
[ -n "$HOST" ] || usage
case "$HOST" in *[!a-z0-9.-]* | .* | -* | *.) die "'$HOST' isn't a space's address (just the host, no https://)" ;; *.*) ;; *) die "'$HOST' isn't a space's address" ;; esac

if [ -z "$APPLY" ]; then
  cat <<EOF
would, for $HOST:
  1. make a link here, on this computer
  2. have the space register it, without its admin token leaving it (one short command; nothing restarts)
  3. print the link: it works once, for 24 hours, and makes whoever accepts it an admin
It stops at 2, with nothing changed, if the space already has an admin.
Dry run. Add --apply, in your own terminal.
EOF
  exit 0
fi

if [ -z "${LCHAT_SPACEADMIN_TEST:-}" ]; then
  [ -z "${CLAUDECODE:-}" ] || die "link --apply is an own-terminal verb — refusing inside an agent shell (transcripts are public, and the link makes an admin)"
  { [ -t 0 ] && [ -t 1 ]; } || die "link --apply needs your own terminal"
fi
command -v "$CARLOS_BIN" >/dev/null || die "the carlos CLI is required, logged in to console.carloku.com"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
(cd "$root" && GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" go build -o "$TMP/lchat" ./cmd/lchat) || die "couldn't build lchat"
read -r secret id hash <<<"$("$TMP/lchat" admin-invite new)"
[ -n "$secret" ] && [ -n "$id" ] && [ -n "$hash" ] || die "couldn't make a link"

# -id=… and not "-id …": an id can start with a dash.
if ! "$CARLOS_BIN" run --account "$ACCOUNT" --app "$APP" --instance "$HOST" --timeout 2m -- \
    admin-invite add "-id=$id" "-claim-hash=$hash"; then
  die "the space didn't register the link, so there is nothing to open. If it said it has no 'admin-invite' command, it needs a newer build first"
fi

cat <<EOF

Open this in a browser that is already signed in to the space, as the person
who should be its admin. Paste it into the address bar.

  https://$HOST/join/setup#$secret

It should say "Become admin". Press Accept (not "Open in the app").
If it says anything else, close it: that browser isn't signed in to the space,
and carrying on would add a second person. The link still works elsewhere.
It works once, for 24 hours. Don't send it to anyone else.

Afterwards, Admin lists "Someone" under "Invited, not here yet". That's the
place this link was holding, and nobody will take it: cancel it.

EOF
