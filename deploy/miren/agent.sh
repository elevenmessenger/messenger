#!/usr/bin/env bash
# Deploy the bot sidecar as its own Miren app, alongside (but separate from) an
# lchat instance. Mirrors deploy/miren.sh: templates a throwaway app.toml so
# git stays clean.
#
# Usage:
#   LCHAT_BASE=https://<host> [ANTHROPIC_API_KEY=sk-ant-...] [LCHAT_INVITE=<T>] \
#     ./deploy/miren/agent.sh <instance>
#
#   <instance>  ->  app "<instance>-bot", disk "<instance>-bot-data"
#
# ANTHROPIC_API_KEY is OPTIONAL: omit it for a deterministic, bot-only sidecar —
# Eleven still welcomes new members and answers slash commands, badges BOT (not
# AI), and declines free-form questions until a key is set. With a key it
# "upgrades" to conversational AI. (Claude/Announcer are unaffected either way.)
#
# LCHAT_INVITE is only needed on the FIRST deploy (the sidecar self-provisions
# and persists its session to the /data disk; later deploys ignore it).
set -euo pipefail

INSTANCE="${1:?usage: deploy/miren/agent.sh <instance>}"
: "${LCHAT_BASE:?set LCHAT_BASE (e.g. https://test-bots.example.com)}"
CLUSTER="${MIREN_CLUSTER:-mycluster}"
APP="${INSTANCE}-bot"

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cp -R "$REPO"/. "$TMP"/
# Trim the context before Miren uploads it (it uploads this dir FIRST, so a fat
# working tree makes every deploy crawl). The agent image only needs agent/ +
# web/static/crypto.js (deps are rebuilt via `npm ci` in Dockerfile.agent), so
# drop the native ios/ build output (~700MB), node_modules everywhere, VCS/agent
# dirs, the local binary, and *.db. Mirrors deploy/miren.sh.
rm -rf "$TMP/.git" "$TMP/ios" "$TMP/.claude" "$TMP/lchat" \
       "$TMP"/*.db "$TMP"/*.db-wal "$TMP"/*.db-shm
find "$TMP" -name node_modules -type d -prune -exec rm -rf {} + 2>/dev/null || true
sed "s/__APP__/$APP/g" "$REPO/.miren/agent.app.toml" > "$TMP/.miren/app.toml"

ENVARGS=(-e "LCHAT_BASE=$LCHAT_BASE")
# Optional: omit for a deterministic, bot-only sidecar (see header).
[ -n "${ANTHROPIC_API_KEY:-}" ] && ENVARGS+=(-e "ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY")
[ -n "${LCHAT_INVITE:-}" ]     && ENVARGS+=(-e "LCHAT_INVITE=$LCHAT_INVITE")
[ -n "${LCHAT_AGENT_NAME:-}" ] && ENVARGS+=(-e "LCHAT_AGENT_NAME=$LCHAT_AGENT_NAME")
[ -n "${LCHAT_MODEL:-}" ]      && ENVARGS+=(-e "LCHAT_MODEL=$LCHAT_MODEL")
# First-boot invites for the other default identities, like LCHAT_INVITE.
[ -n "${LCHAT_ANNOUNCER_INVITE:-}" ] && ENVARGS+=(-e "LCHAT_ANNOUNCER_INVITE=$LCHAT_ANNOUNCER_INVITE")
[ -n "${LCHAT_ELEVEN_INVITE:-}" ]    && ENVARGS+=(-e "LCHAT_ELEVEN_INVITE=$LCHAT_ELEVEN_INVITE")

echo "Deploying sidecar '$APP' (cluster $CLUSTER) -> $LCHAT_BASE"
miren deploy -d "$TMP" -C "$CLUSTER" -f "${ENVARGS[@]}"
echo "✅ sidecar '$APP' deployed. Logs: miren logs -a $APP -C $CLUSTER"
