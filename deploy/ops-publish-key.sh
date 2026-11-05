#!/usr/bin/env bash
# 🤖 ops publish-key — keep the server release signing seed in this Mac's
# login keychain, so `ops publish` / `ops promote` sign with nobody at the
# keyboard (an AI session can release; release-server.sh reads the keychain
# before Bitwarden).
#
#   <seed on stdin> | ./deploy/ops publish-key store
#   ./deploy/ops publish-key status        is it there? (never prints the seed)
#
# e.g. from Bitwarden, in your own terminal:
#   bw get item "Eleven Messenger server release signing key" \
#     | jq -r '.fields[]? | select((.value|length)>40).value' | ./deploy/ops publish-key store
set -euo pipefail
SERVICE="eleven-release-signing-key"
case "${1:-}" in
store)
  seed="$(cat)"; seed="${seed//[$'\r\n ']/}"
  [ "${#seed}" -gt 40 ] || { echo "ops publish-key: that doesn't look like the base64 seed (pipe it on stdin)" >&2; exit 1; }
  # -U updates in place; -T trusts /usr/bin/security (what release-server.sh
  # reads with) so no dialog interrupts an unattended publish.
  security add-generic-password -U -s "$SERVICE" -a seed -l "Eleven server release signing key" \
    -T /usr/bin/security -w "$seed"
  unset seed
  echo "ops publish-key: stored in the login keychain ($SERVICE)"
  ;;
status)
  if security find-generic-password -s "$SERVICE" >/dev/null 2>&1; then echo "ops publish-key: present ($SERVICE)"
  else echo "ops publish-key: not stored — see ./deploy/ops publish-key"; exit 1; fi
  ;;
*) sed -n '7,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
