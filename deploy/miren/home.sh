#!/usr/bin/env bash
# Deploy the home server (home/ — the anonymous passkey-gated backup store) as
# its own Miren app. Mirrors deploy/miren.sh: templates a throwaway app.toml
# in a temp dir so git stays clean; a plain redeploy PRESERVES the disk (never
# delete the app to update it — that wipes users' backups).
#
# Usage: ./deploy/miren/home.sh <instance> <hostname>
#   ./deploy/miren/home.sh home home.elevenmessenger.com
#
# There is no admin token: the home server has no admin surface. The only
# per-instance knob is LCHAT_HOME_ORIGIN (the WebAuthn Relying Party origin) —
# derived from <hostname> here. NOTE: changing the hostname later orphans
# existing passkeys (they're bound to the RP ID), so pick it once.
set -euo pipefail

INSTANCE="${1:?usage: deploy/miren/home.sh <instance> <hostname>}"
HOST="${2:?usage: deploy/miren/home.sh <instance> <hostname>}"
CLUSTER="${MIREN_CLUSTER:-mycluster}"

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Build context = the source, with instance-specific app name + disk name.
# The Dockerfile and app.toml live under home/ (keeping the messenger's
# defaults untouched); stage them where Miren expects them.
cp -R "$REPO"/. "$TMP"/
# Trim the context before Miren uploads it (same reasoning as deploy/miren.sh:
# Miren uploads this dir FIRST, so a fat working tree makes every deploy slow).
# Drop what the home image never needs: the native ios/ build output (~700MB),
# node_modules, VCS/editor/agent dirs, the local binary, and *.db — the local
# SQLite holding user data, which must never leave the machine. home/ is kept
# (it's the app being built). The build only compiles ./home from the shared
# module, so none of these are needed.
rm -rf "$TMP/.git" "$TMP/ios" "$TMP/.claude" "$TMP/lchat" \
       "$TMP"/*.db "$TMP"/*.db-wal "$TMP"/*.db-shm
find "$TMP" -name node_modules -type d -prune -exec rm -rf {} + 2>/dev/null || true
cp "$REPO/home/Dockerfile" "$TMP/Dockerfile.home"
sed -e "s/^name = \"home\"\$/name = \"$INSTANCE\"/" \
    -e "s/^name = \"home-data\"\$/name = \"${INSTANCE}-data\"/" \
    "$REPO/home/app.toml" > "$TMP/.miren/app.toml"

echo "Deploying '$INSTANCE'  (disk: ${INSTANCE}-data,  host: $HOST,  cluster: $CLUSTER)"
miren deploy -d "$TMP" -C "$CLUSTER" -f \
  -e LCHAT_HOME_DB=/data/home.db -e "LCHAT_HOME_ORIGIN=https://$HOST"
miren route set "$HOST" "$INSTANCE" -C "$CLUSTER"

echo
echo "✅ '$INSTANCE' deployed and routed to $HOST"
echo "   No admin token exists (nothing to store). Verify at https://$HOST/"
echo "   Last step (if needed): add DNS  $HOST  A  ->  <server IP>  (TLS auto-provisions after)."
