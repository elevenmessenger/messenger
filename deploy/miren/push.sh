#!/usr/bin/env bash
# Deploy the push relay (push/ — the central APNs signer) as its own Miren app.
# Mirrors deploy/miren/home.sh: templates a throwaway app.toml in a temp dir so git
# stays clean; a plain redeploy PRESERVES the disk (which holds the minted
# per-instance tokens — never delete the app to update it).
#
# The Apple .p8 signing key lives ONLY on this app. It is read from the caller's
# env (LCHAT_APNS_KEY + _KEY_ID / _TEAM_ID / _TOPIC — same names deploy/miren.sh
# uses) and passed with `-e` (Miren doesn't inject `-s` sensitive vars into the
# container). Pass LCHAT_APNS_KEY base64-packed; the relay decodes it.
#
# Usage: ./deploy/miren/push.sh <instance> <hostname> [admin-token]
#   ./deploy/miren/push.sh push push.elevenmessenger.com
#
# Reuse the admin token on redeploy (omitting it mints a new one, which would
# invalidate the saved token). Recover it with:
#   miren env get LCHAT_ADMIN_TOKEN -u -a push -C <cluster>
set -euo pipefail

INSTANCE="${1:?usage: deploy/miren/push.sh <instance> <hostname> [admin-token]}"
HOST="${2:?usage: deploy/miren/push.sh <instance> <hostname> [admin-token]}"
TOKEN="${3:-$(openssl rand -base64 32 | tr -d '\n' | tr '+/' '-_' | tr -d '=')}"
CLUSTER="${MIREN_CLUSTER:-mycluster}"

for v in LCHAT_APNS_KEY LCHAT_APNS_KEY_ID LCHAT_APNS_TEAM_ID LCHAT_APNS_TOPIC; do
  [ -n "${!v:-}" ] || { echo "error: $v must be set (the .p8 signing config lives only on the relay)" >&2; exit 1; }
done

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Build context = the source, with instance-specific app + disk name. Trim the
# upload context (same reasoning as deploy/miren/home.sh): drop the native ios/ build
# output (~700MB), node_modules, VCS/editor/agent dirs, the local binary, and
# *.db — the local SQLite holding data, which must never leave the machine.
cp -R "$REPO"/. "$TMP"/
rm -rf "$TMP/.git" "$TMP/ios" "$TMP/.claude" "$TMP/lchat" \
       "$TMP"/*.db "$TMP"/*.db-wal "$TMP"/*.db-shm
find "$TMP" -name node_modules -type d -prune -exec rm -rf {} + 2>/dev/null || true
cp "$REPO/push/Dockerfile" "$TMP/Dockerfile.push"
sed -e "s/^name = \"push\"\$/name = \"$INSTANCE\"/" \
    -e "s/^name = \"push-data\"\$/name = \"${INSTANCE}-data\"/" \
    "$REPO/push/app.toml" > "$TMP/.miren/app.toml"

echo "Deploying '$INSTANCE'  (disk: ${INSTANCE}-data,  host: $HOST,  cluster: $CLUSTER)"
miren deploy -d "$TMP" -C "$CLUSTER" -f \
  -e LCHAT_PUSH_DB=/data/push.db \
  -e "LCHAT_ADMIN_TOKEN=$TOKEN" \
  -e "LCHAT_APNS_KEY=$LCHAT_APNS_KEY" \
  -e "LCHAT_APNS_KEY_ID=$LCHAT_APNS_KEY_ID" \
  -e "LCHAT_APNS_TEAM_ID=$LCHAT_APNS_TEAM_ID" \
  -e "LCHAT_APNS_TOPIC=$LCHAT_APNS_TOPIC"
miren route set "$HOST" "$INSTANCE" -C "$CLUSTER"

echo
echo "✅ '$INSTANCE' deployed and routed to $HOST"
echo "   Recover the admin token: miren env get LCHAT_ADMIN_TOKEN -u -a $INSTANCE -C $CLUSTER"
echo "   Health check:            https://$HOST/healthz"
echo "   Mint a per-instance token (store it in the instance's 1Password item):"
echo "     TOK=\$(miren env get LCHAT_ADMIN_TOKEN -u -a $INSTANCE -C $CLUSTER)"
echo "     curl -sX POST https://$HOST/api/admin/tokens -H \"Authorization: Bearer \$TOK\" -d '{\"label\":\"<host>\"}'"
echo "   Last step (if needed): add DNS  $HOST  A  ->  <server IP>  (TLS auto-provisions after)."
