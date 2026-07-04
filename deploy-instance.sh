#!/usr/bin/env bash
# Spin up an additional, fully-isolated lchat instance from the single committed
# app.toml — its own Miren app, disk, admin token, and route. Keeps git clean:
# no per-instance config files.
#
# Usage: ./deploy-instance.sh <instance> <hostname> [admin-token]
#   ./deploy-instance.sh paja paja.luan.chat
#
# Miren's app.toml has no variable interpolation, so we template a throwaway copy
# in a temp dir (unique app name + unique disk name) and deploy from there.
set -euo pipefail

INSTANCE="${1:?usage: deploy-instance.sh <instance> <hostname> [admin-token]}"
HOST="${2:?usage: deploy-instance.sh <instance> <hostname> [admin-token]}"
TOKEN="${3:-$(openssl rand -base64 32 | tr -d '\n' | tr '+/' '-_' | tr -d '=')}"
CLUSTER="${MIREN_CLUSTER:-luanchat}"

REPO="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Build context = the source, with instance-specific app name + disk name.
cp -R "$REPO"/. "$TMP"/
# Trim the context before Miren uploads it. Docker applies .dockerignore at BUILD
# time, but Miren uploads this dir FIRST — so a fat working tree makes every
# deploy slow. Drop what the server image never needs: the native ios/ build
# output (~700MB), the sibling Node apps' node_modules (~260MB), VCS/editor/agent
# dirs, the local binary, and *.db (local SQLite holding user data — must never
# leave the machine). Mirrors .dockerignore, plus node_modules everywhere.
rm -rf "$TMP/.git" "$TMP/ios" "$TMP/.claude" "$TMP/lchat" \
       "$TMP"/*.db "$TMP"/*.db-wal "$TMP"/*.db-shm
find "$TMP" -name node_modules -type d -prune -exec rm -rf {} + 2>/dev/null || true
sed -e "s/^name = \"lchat\"\$/name = \"$INSTANCE\"/" \
    -e "s/^name = \"lchat-data\"\$/name = \"${INSTANCE}-data\"/" \
    "$REPO/.miren/app.toml" > "$TMP/.miren/app.toml"

echo "Deploying '$INSTANCE'  (disk: ${INSTANCE}-data,  host: $HOST,  cluster: $CLUSTER)"
# APNs for the native app: forward whichever transport the caller configured.
# Relay mode (LCHAT_PUSH_RELAY_URL + _TOKEN) points the instance at
# push.elevenmessenger.com and needs no .p8 here; direct mode forwards the raw
# LCHAT_APNS_* signing key (legacy — the p8 lives on the box). The app prefers
# relay when both are set, so an instance can migrate in two steps. All are
# no-ops when unset.
EXTRA=()
for v in LCHAT_APNS_KEY LCHAT_APNS_KEY_ID LCHAT_APNS_TEAM_ID LCHAT_APNS_TOPIC \
         LCHAT_PUSH_RELAY_URL LCHAT_PUSH_RELAY_TOKEN; do
  [ -n "${!v:-}" ] && EXTRA+=(-e "$v=${!v}")
done
miren deploy -d "$TMP" -C "$CLUSTER" -f \
  -e LCHAT_DB=/data/lchat.db -e "LCHAT_ADMIN_TOKEN=$TOKEN" ${EXTRA[@]+"${EXTRA[@]}"}
miren route set "$HOST" "$INSTANCE" -C "$CLUSTER"

URL="https://$HOST/admin#token=$TOKEN"
command -v pbcopy >/dev/null 2>&1 && printf '%s' "$URL" | pbcopy && COPIED=" (copied to clipboard)" || COPIED=""
echo
echo "✅ '$INSTANCE' deployed and routed to $HOST"
echo "   Admin URL is https://$HOST/admin#token=…${COPIED}"
echo "   Recover the token anytime: miren env get LCHAT_ADMIN_TOKEN -u -a $INSTANCE -C $CLUSTER"
echo "   Last step: add DNS  $HOST  A  ->  <server IP>  (TLS auto-provisions after)."
