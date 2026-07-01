#!/usr/bin/env bash
# Create the "Deploys" announcer bot on an instance and keep its identity here,
# on the operator machine (deploys run from here, so announcements do too).
#
# Mints an admin agent-invite (with Helpers-catalog metadata so members can add
# the bot to their groups), then claims it headlessly via agent/provision.mjs.
# The resulting session file — the bot's device token + private key — lands in
# $LCHAT_ANNOUNCERS_DIR (default ~/.lchat/announcers/<host>.json). Keep it out
# of the repo and back it up; without it the announcer identity is unrecoverable.
#
# Usage: ./provision-announcer.sh <app> <host> [bot-name]
#   ./provision-announcer.sh test-bots test-bots.luan.chat
#   MIREN_CLUSTER=miren-test ./provision-announcer.sh lchat lchat.run.garden
set -euo pipefail

APP="${1:?usage: provision-announcer.sh <app> <host> [bot-name]}"
HOST="${2:?usage: provision-announcer.sh <app> <host> [bot-name]}"
NAME="${3:-Deploys}"
CLUSTER="${MIREN_CLUSTER:-luanchat}"
DIR="${LCHAT_ANNOUNCERS_DIR:-$HOME/.lchat/announcers}"
REPO="$(cd "$(dirname "$0")" && pwd)"
SESSION="$DIR/$HOST.json"

if [ -e "$SESSION" ]; then
  echo "Already provisioned: $SESSION (delete it to re-provision)" >&2
  exit 1
fi
mkdir -p "$DIR"

TOK="$(miren env get LCHAT_ADMIN_TOKEN -u -a "$APP" -C "$CLUSTER")"
[ -n "$TOK" ] || { echo "Couldn't recover admin token for $APP ($CLUSTER)" >&2; exit 1; }

# The invite secret T never reaches the server — only the id derived from it
# (same client-side scheme as the admin console; see web/static/admin.js).
read -r T ID < <(REPO="$REPO" node -e '
  import(new URL("web/static/crypto.js", "file://" + process.env.REPO + "/")).then(async (c) => {
    const T = c.randomSecret();
    const { id } = await c.deriveInvite(T);
    console.log(T + " " + id);
  });
')

BODY="$(printf '{"label":"%s","id":"%s","wrapped":"","agent":true,"model":"","system_prompt":"","docs":"","description":"Posts a short summary here whenever new code is deployed","available_to_members":true}' "$NAME" "$ID")"
RES="$(curl -fsS -X POST -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
  "https://$HOST/api/admin/key-invites" -d "$BODY")"
echo "invite minted: $RES"

LCHAT_BASE="https://$HOST" LCHAT_INVITE="$T" LCHAT_AGENT_NAME="$NAME" LCHAT_SESSION="$SESSION" \
  node "$REPO/agent/provision.mjs"

echo "✅ '$NAME' announcer for $HOST — session at $SESSION"
echo "   Members can now add it to groups from ➕ → Helpers."
echo "   Announce with: ./announce-deploy.sh \"what changed\""
