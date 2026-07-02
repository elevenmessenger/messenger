#!/usr/bin/env bash
#
# Spin up N local lchat instances (default 3) on consecutive ports, each a
# fully-isolated server with its own DB + admin token, and print their app and
# admin URLs. Use these to test the multi-server sidebar: join a chat on one
# server, then use the sidebar ＋ to paste an invite from a *different* server
# (a different origin) and watch it appear as its own chip.
#
# Each server is a separate origin (localhost:PORT), which is exactly what the
# cross-origin join path needs — no deploy required.
#
#   ./dev-servers.sh          # 3 servers on :1747, :1748, :1749 (DBs persist)
#   ./dev-servers.sh 4        # 4 servers
#   ./dev-servers.sh --fresh  # wipe the DBs first (reset all identities)
#
# Ctrl-C stops every server. DBs persist between runs (in .devservers/) so your
# joined identities survive a restart; pass --fresh to start clean.
set -euo pipefail

cd "$(dirname "$0")"

COUNT=3
BASE_PORT="${LCHAT_DEV_PORT:-1747}" # override to run a second set side-by-side
FRESH=0
for arg in "$@"; do
  case "$arg" in
    --fresh) FRESH=1 ;;
    ''|*[!0-9]*) ;; # ignore flags / non-numeric args
    *) COUNT="$arg" ;;
  esac
done

DATA_DIR="${LCHAT_DEV_DIR:-.devservers}" # ditto: keep a second set's DBs separate
mkdir -p "$DATA_DIR"
if [ "$FRESH" = 1 ]; then
  rm -f "$DATA_DIR"/*.db "$DATA_DIR"/*.db-wal "$DATA_DIR"/*.db-shm
  echo "Wiped dev databases. Browsers that joined before the wipe now hold dead"
  echo "tokens — they'll show \"This chat doesn't recognise you\"; rejoin by invite."
fi

echo "Building lchat…"
go build -o "$DATA_DIR/lchat" .

PIDS=()
CLEANED=0
cleanup() {
  [ "$CLEANED" = 1 ] && return
  CLEANED=1
  echo
  echo "Stopping servers…"
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

for i in $(seq 0 $((COUNT - 1))); do
  port=$((BASE_PORT + i))
  token="dev-admin-$((i + 1))"
  LCHAT_ADMIN_TOKEN="$token" LCHAT_DB="$DATA_DIR/server$((i + 1)).db" ADDR=":$port" \
    "$DATA_DIR/lchat" >"$DATA_DIR/server$((i + 1)).log" 2>&1 &
  PIDS+=("$!")
done

sleep 1.5 # let them bind before we probe + print

# Turn on member invites everywhere: connections are made by invite (the admin
# console's invites only bring people onto a server), so demo/test servers are
# useless without it. Also give each instance a distinct display name so the
# server switcher shows names, not hosts. Harmless if already set.
for i in $(seq 0 $((COUNT - 1))); do
  curl -s -o /dev/null -X POST "http://localhost:$((BASE_PORT + i))/api/admin/settings" \
    -H "Authorization: Bearer dev-admin-$((i + 1))" \
    -H "Content-Type: application/json" \
    -d '{"user_invites": true}' || true
  # Only name an instance that still has the compiled-in default ("lchat"),
  # so a name set by hand in the admin console survives restarts.
  title=$(curl -s "http://localhost:$((BASE_PORT + i))/" | sed -n 's/.*<title>\(.*\)<\/title>.*/\1/p')
  if [ "$title" = "lchat" ]; then
    curl -s -o /dev/null -X POST "http://localhost:$((BASE_PORT + i))/api/admin/group" \
      -H "Authorization: Bearer dev-admin-$((i + 1))" \
      -H "Content-Type: application/json" \
      -d "{\"name\": \"Dev Server $((i + 1))\"}" || true
  fi
done

echo
echo "══════════════════════════════════════════════════════════════"
echo "  lchat dev servers ($COUNT) — Ctrl-C to stop all"
echo "══════════════════════════════════════════════════════════════"
for i in $(seq 0 $((COUNT - 1))); do
  port=$((BASE_PORT + i))
  token="dev-admin-$((i + 1))"
  code=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:$port/" || echo "000")
  if [ "$code" = 200 ]; then status="up"; else status="DOWN ($code) — see $DATA_DIR/server$((i + 1)).log"; fi
  echo
  echo "  Server $((i + 1))  [$status]"
  echo "    app:   http://localhost:$port/"
  echo "    admin: http://localhost:$port/admin#token=$token"
done
echo
echo "──────────────────────────────────────────────────────────────"
echo "  How people connect (the roster is connections-only):"
echo "   • The ADMIN invite (admin URL → People → Create invite) only"
echo "     brings someone onto a server — use it for the FIRST person."
echo "   • Everyone else: an existing member does New chat → “Invite"
echo "     someone” and shares that link — joining it lands you in a DM"
echo "     with them. (Member invites are pre-enabled on these servers.)"
echo "   • One identity per browser profile per server: use an incognito"
echo "     window / another profile / another browser for each extra user."
echo
echo "  To test the multi-server sidebar:"
echo "   1. Join server 1 (admin invite), and have a friend on server 2"
echo "      (in another browser context) mint you an “Invite someone” link."
echo "   2. In the sidebar, click ＋ and paste that link — it joins across"
echo "      origins and shows up as its own chip you can switch to."
echo "──────────────────────────────────────────────────────────────"
echo
echo "  Logs: $DATA_DIR/server*.log"
echo

wait # hold the servers in the foreground until Ctrl-C
