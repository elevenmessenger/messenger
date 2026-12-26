#!/usr/bin/env bash
# Deploy the dev agent as its OWN Miren app — a separate trust domain from the
# chat sidecar and the lchat server (see docs/dev-agent.md). Mirrors
# deploy-agent.sh: templates a throwaway app.toml so git stays clean.
#
# Try it LOCALLY first (devagent/README.md) — it needs no deploy at all.
#
# Usage:
#   LCHAT_BASE=https://<host> ANTHROPIC_API_KEY=sk-ant-... \
#   GITHUB_TOKEN=github_pat_... \
#   DEVAGENT_REPO_URL=https://github.com/elevenmessenger/messenger.git \
#   [LCHAT_INVITE=<T>] [DEVAGENT_ALLOW_DEPLOY=1] [DEVAGENT_NAME=Dev] \
#     ./deploy-devagent.sh <name>          # -> app "<name>-devbot"
#
# LCHAT_INVITE is only needed on the FIRST deploy (the identity persists to /data).
set -euo pipefail

NAME="${1:?usage: deploy-devagent.sh <name>}"
: "${LCHAT_BASE:?set LCHAT_BASE (e.g. https://test.luan.chat)}"
: "${ANTHROPIC_API_KEY:?set ANTHROPIC_API_KEY}"
: "${GITHUB_TOKEN:?set GITHUB_TOKEN (fine-grained PAT: contents + PRs on the repo)}"
: "${DEVAGENT_REPO_URL:?set DEVAGENT_REPO_URL (the repo clone URL)}"
CLUSTER="${MIREN_CLUSTER:-luanchat}"
APP="${NAME}-devbot"

REPO="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cp -R "$REPO"/. "$TMP"/
rm -rf "$TMP/.git"
sed "s/__APP__/$APP/g" "$REPO/.miren/devagent.app.toml" > "$TMP/.miren/app.toml"

ENVARGS=(
  -e "LCHAT_BASE=$LCHAT_BASE"
  -e "ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY"
  -e "GITHUB_TOKEN=$GITHUB_TOKEN"
  -e "DEVAGENT_REPO_URL=$DEVAGENT_REPO_URL"
)
[ -n "${LCHAT_INVITE:-}" ]          && ENVARGS+=(-e "LCHAT_INVITE=$LCHAT_INVITE")
[ -n "${DEVAGENT_NAME:-}" ]         && ENVARGS+=(-e "DEVAGENT_NAME=$DEVAGENT_NAME")
[ -n "${DEVAGENT_ALLOW_DEPLOY:-}" ] && ENVARGS+=(-e "DEVAGENT_ALLOW_DEPLOY=$DEVAGENT_ALLOW_DEPLOY")
[ -n "${DEVAGENT_THREAD:-}" ]       && ENVARGS+=(-e "DEVAGENT_THREAD=$DEVAGENT_THREAD")

echo "Deploying dev agent '$APP' (cluster $CLUSTER) -> $LCHAT_BASE"
miren deploy -d "$TMP" -C "$CLUSTER" -f "${ENVARGS[@]}"
echo "✅ dev agent '$APP' deployed. Logs: miren logs -a $APP -C $CLUSTER"
