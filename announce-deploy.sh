#!/usr/bin/env bash
# Post a deploy announcement to every instance that has a provisioned announcer
# (see provision-announcer.sh). Run it after deploying — the "Deploys" bot posts
# the message, E2E-encrypted, into each group/DM it's been added to. Instances
# without an announcer session are simply not announced to.
#
# Usage: ./announce-deploy.sh "Helpers catalog: find bots under ➕ → Helpers"
set -euo pipefail

MSG="${*:?usage: announce-deploy.sh \"what changed\"}"
DIR="${LCHAT_ANNOUNCERS_DIR:-$HOME/.lchat/announcers}"
REPO="$(cd "$(dirname "$0")" && pwd)"

shopt -s nullglob
SESSIONS=("$DIR"/*.json)
if [ ${#SESSIONS[@]} -eq 0 ]; then
  echo "No announcer sessions in $DIR — run provision-announcer.sh first." >&2
  exit 1
fi

FAIL=0
for f in "${SESSIONS[@]}"; do
  host="$(basename "$f" .json)"
  LCHAT_BASE="https://$host" LCHAT_SESSION="$f" node "$REPO/agent/announce.mjs" "$MSG" || FAIL=1
done
exit $FAIL
