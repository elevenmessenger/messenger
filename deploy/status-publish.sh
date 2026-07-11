#!/usr/bin/env bash
# 🤖 Public status publish (issue #550 Parts 11/12): every 5 minutes, build two
# small world-readable JSONs — fleet.json (fleet state) and books.json (the
# books: Stripe aggregates) — and upload them plus the static viewer pages to
# the public status bucket (infra/prod/status.tf). docs/status.md is the
# operator guide.
#
# ============================ PRIVACY — NON-NEGOTIABLE ========================
# Everything this script uploads is PUBLIC. The rules (decision #19 in #550:
# income publishes AGGREGATED, never per-payer; invariant 12: no PII in our
# stores, so none can leak here — but we hold the line at the aggregation
# boundary anyway):
#
#   fleet.json — AGGREGATES ONLY. Totals, counts, version distribution,
#     service up/down booleans, replication health. NEVER a hostname (member
#     spaces obviously, but also test-* canaries — the simple rule is NO
#     hostnames at all), never per-space member/message counts, never anything
#     keyed by space. Hostnames are read internally (to match sockets) and
#     must never reach the JSON.
#
#   books.json — AGGREGATED INCOME ONLY. Active-subscription count (by tier —
#     tier names are the public price book), MRR total in EUR, gross collected
#     this month. NEVER customer ids, emails, subscription ids, per-payer
#     lines, or timestamps of individual payments. The Stripe key is read for
#     the API calls and must never be echoed, logged, or uploaded.
#
# Adding a field? It must be an aggregate over the whole fleet / all payers,
# or it doesn't ship.
# ==============================================================================
#
# Privilege: runs as the lchat user, not root — least privilege that works:
#   - /data/registry.db and /data/cloud.env are lchat-owned on the hardened
#     box (all units run as lchat since PR #186; /data is owned by it).
#   - `systemctl is-active` and `ss -xlH` are unprivileged read-only queries.
#   - the journal read (replication lag) needs the systemd-journal group,
#     granted via SupplementaryGroups in the unit below.
# Only `install` (writing units, enabling the timer) needs root.
#
# Usage:
#   status-publish.sh                 # build + upload (what the timer runs)
#   status-publish.sh install         # root: install unit + timer, enable
#   status-publish.sh --dry-run DIR   # build both JSONs into DIR from
#                                     # self-constructed fake registry/Stripe
#                                     # fixtures; no box state touched, no
#                                     # upload — the committed contract test
#
# Prerequisites on the box:
#   /data/status.env  — AWS creds for the status-publisher IAM user
#                       (infra/prod/status.tf; Put/Get/List on the status
#                       bucket only, no Delete). chown lchat, chmod 0600.
#   /opt/lchat/status-pages/ — the viewer pages, copied from web/status/
#                       (index.html, books.html, icon-192.png).
#   aws CLI + sqlite3 (apt install awscli sqlite3).
set -euo pipefail

BUCKET=${STATUS_BUCKET:-eleven-status-427880590669}
REGION=${STATUS_REGION:-eu-west-1}
REGISTRY_DB=${STATUS_REGISTRY_DB:-/data/registry.db}
CLOUD_ENV=${STATUS_CLOUD_ENV:-/data/cloud.env}
STATUS_ENV=${STATUS_ENV_FILE:-/data/status.env}
PAGES_DIR=${STATUS_PAGES_DIR:-/opt/lchat/status-pages}
STRIPE_API=${STATUS_STRIPE_API:-https://api.stripe.com}
SELF=/opt/lchat/status-publish.sh
UNIT=/etc/systemd/system/lchat-status.service
TIMER=/etc/systemd/system/lchat-status.timer

DRY_RUN=""
FIXDIR=""

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# sq runs a query against an on-disk DB with a busy timeout (the router writes
# the registry concurrently); sqj evaluates JSON expressions in :memory:. All
# JSON this script emits is BUILT BY SQLITE's json functions, never by string
# interpolation in bash — DB/Stripe-sourced strings (versions, tier keys) get
# escaped correctly and can't break or inject into the output.
sq()  { sqlite3 -cmd '.timeout 3000' "$REGISTRY_DB" "$1"; }
sqj() { sqlite3 :memory: "$1"; }

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---- box probes (each has a dry-run twin so --dry-run exercises the same
# ---- aggregation code with no live systemctl/ss/journalctl) ------------------

# svc_active <unit> — unprivileged read-only state query.
svc_active() {
  if [ -n "$DRY_RUN" ]; then grep -qxF "$1" "$FIXDIR/active-units.txt"; return; fi
  systemctl is-active --quiet "$1"
}

# listening_sockets — the kernel's list of LISTENING unix sockets. This is the
# awake test for hibernating hosts, and the choice matters:
#   - Socket-file EXISTENCE is NOT sound: an instance unlinks a stale socket
#     file on start (main.go listen()) but never unlinks on exit, so a slept
#     instance leaves the file behind. Existence would count every host that
#     has ever woken as awake forever.
#   - Dialing the socket (curl --unix-socket) IS sound but touches the
#     instance — a probe every 5 minutes must not risk interacting with the
#     activator's idle accounting or show up in instance logs.
#   - `ss -xlH` reads the socket table: an entry exists iff a process has the
#     path BOUND AND LISTENING right now (the activator's children bind the
#     same /run/lchat/<host>.sock path systemd units use). Zero side effects.
listening_sockets() {
  if [ -n "$DRY_RUN" ]; then cat "$FIXDIR/listening.txt"; return; fi
  if command -v ss >/dev/null 2>&1; then ss -xlH 2>/dev/null || true; fi
}

# replication_lag_json — seconds since the fleet replicator (lchat-litestream,
# deploy/fleet-backup.sh) last logged anything: an approximation of replication
# lag (litestream logs each sync; a healthy replicator is chatty, a wedged one
# goes silent). "null" when the journal is unreadable or empty — published as
# null, never faked.
replication_lag_json() {
  if [ -n "$DRY_RUN" ]; then cat "$FIXDIR/replication-lag.txt"; return; fi
  local line ts now
  line=$(journalctl -u lchat-litestream -n1 -o json 2>/dev/null || true)
  if [ -z "$line" ]; then echo "null"; return; fi
  printf '%s' "$line" > "$TMP/journal.json"
  ts=$(sqj "SELECT CAST(json_extract(readfile('$TMP/journal.json'), '\$.__REALTIME_TIMESTAMP') AS INTEGER) / 1000000" || echo "")
  if [ -z "$ts" ] || [ "$ts" = "0" ]; then echo "null"; return; fi
  now=$(date -u +%s)
  echo $((now - ts))
}

# ---- fleet.json --------------------------------------------------------------

build_fleet() {
  local out=$1 now total systemd_n hib awake_json asleep_json versions
  now=$(now_iso)

  total=$(sq "SELECT COUNT(*) FROM routes WHERE kind='instance'")
  hib=$(sq "SELECT COUNT(*) FROM routes WHERE kind='instance' AND hibernate=1")
  systemd_n=$((total - hib))

  # Awake = hibernating hosts whose socket is currently bound+listening (see
  # listening_sockets above). Hostnames stay inside this loop — only the
  # counts leave it. If `ss` is unavailable the split is published as null
  # (unknown), never guessed.
  if [ -n "$DRY_RUN" ] || command -v ss >/dev/null 2>&1; then
    local listening awake=0 sock
    listening=$(listening_sockets)
    while IFS= read -r sock; do
      [ -z "$sock" ] && continue
      # -F fixed-string match: every socket path starts /run/lchat/, so one
      # path can never be a substring of another host's line.
      if printf '%s\n' "$listening" | grep -qF "$sock"; then awake=$((awake+1)); fi
    done < <(sq "SELECT socket FROM routes WHERE kind='instance' AND hibernate=1")
    awake_json=$awake
    asleep_json=$((hib - awake))
  else
    awake_json=null
    asleep_json=null
  fi

  # Version distribution: version strings and counts only (git SHAs /
  # release versions — already public via the signed release feed). No
  # hostnames, ever.
  versions=$(sq "SELECT COALESCE(json_group_array(json_object('version', v, 'count', c)), json('[]'))
                 FROM (SELECT CASE WHEN version='' THEN 'unknown' ELSE version END AS v, COUNT(*) AS c
                       FROM routes WHERE kind='instance' GROUP BY v ORDER BY c DESC, v)")

  local home_up=false push_up=false cloud_up=false connect_up=false rep_ok=false
  svc_active lchat-home    && home_up=true
  svc_active lchat-push    && push_up=true
  svc_active lchat-cloud   && cloud_up=true
  svc_active lchat-connect && connect_up=true
  svc_active lchat-litestream && rep_ok=true
  local lag
  lag=$(replication_lag_json)

  # Assembled by sqlite json_object: the only interpolated values are
  # script-controlled numerals/booleans and the sqlite-built versions array.
  sqj "SELECT json_object(
    'generated_at', '$now',
    'instances', json_object(
      'total', $total,
      'systemd', $systemd_n,
      'hibernating', $hib,
      'awake', json('$awake_json'),
      'asleep', json('$asleep_json')),
    'versions', json('$(printf '%s' "$versions" | sed "s/'/''/g")'),
    'services', json_object(
      'home', json('$home_up'),
      'push', json('$push_up'),
      'cloud', json('$cloud_up'),
      'connect', json('$connect_up')),
    'replication', json_object(
      'healthy', json('$rep_ok'),
      'lag_seconds', json('$lag')))" > "$out"
}

# ---- books.json --------------------------------------------------------------

# stripe_get <path-and-query> <outfile> — one authenticated GET. The key rides
# only in the header; -sS keeps curl from ever printing it. Dry-run reads
# numbered fixture files instead (same downstream aggregation code).
STRIPE_FIXTURE_N=0
stripe_get() {
  if [ -n "$DRY_RUN" ]; then
    STRIPE_FIXTURE_N=$((STRIPE_FIXTURE_N + 1))
    local kind=subs
    case "$1" in /v1/balance_transactions*) kind=bal ;; esac
    cp "$FIXDIR/stripe-$kind-$STRIPE_FIXTURE_N.json" "$2"
    return
  fi
  curl -sSg --fail --max-time 30 -H "Authorization: Bearer $STRIPE_KEY" \
    "$STRIPE_API$1" > "$2"
}

# fetch_pages <path> <query> <prefix> — follow Stripe's cursor pagination
# (has_more + starting_after) into $TMP/<prefix>-N.json. Hard cap of 50 pages
# (5000 objects) keeps a pathological account from wedging the run. Every
# failure is an explicit `return 1` — callers run this inside an `if !`, where
# set -e is suspended, and a half-fetched month must degrade to "unavailable",
# never aggregate to zeros that read as "no income".
fetch_pages() {
  local path=$1 query=$2 prefix=$3 after="" n=0 f has_more
  while :; do
    n=$((n + 1))
    f="$TMP/$prefix-$n.json"
    stripe_get "$path?limit=100${query:+&$query}${after:+&starting_after=$after}" "$f" || return 1
    # A page that isn't a valid list envelope is a failed/garbled fetch.
    [ "$(sqj "SELECT json_valid(readfile('$f')) AND json_type(readfile('$f'), '\$.data')='array'")" = "1" ] || return 1
    has_more=$(sqj "SELECT json_extract(readfile('$f'), '\$.has_more')")
    [ "$has_more" = "1" ] && [ "$n" -lt 50 ] || break
    after=$(sqj "SELECT json_extract(readfile('$f'), '\$.data[#-1].id')")
    [ -n "$after" ] || return 1
  done
  # Reset the fixture counter so the next endpoint's dry-run pages start at 1.
  STRIPE_FIXTURE_N=0
}

books_unavailable() { # $1=out $2=reason (a fixed, script-controlled string)
  sqj "SELECT json_object('generated_at', '$(now_iso)', 'available', json('false'), 'reason', '$2')" > "$1"
}

build_books() {
  local out=$1 now month month_start
  now=$(now_iso)

  # The Stripe key comes from the cloud provisioner's env (billing.go reads the
  # same var). Absent → billing isn't configured here; publish an honest
  # "unavailable" rather than zeros that would read as "no income".
  STRIPE_KEY=$(grep -E '^LCHAT_STRIPE_SECRET_KEY=' "$CLOUD_ENV" 2>/dev/null | head -n1 | cut -d= -f2- || true)
  if [ -z "${STRIPE_KEY:-}" ]; then
    books_unavailable "$out" "billing not configured"
    return
  fi

  # Month boundary via sqlite (portable — GNU/BSD date flags differ).
  month=$(sqj "SELECT strftime('%Y-%m','now')")
  month_start=$(sqj "SELECT strftime('%s', datetime('now','start of month'))")

  # The two aggregation sources (decision #19 — these are the ONLY Stripe
  # reads, both fleet-wide):
  #   GET /v1/subscriptions?status=active&limit=100 (+ cursor pages)
  #     → active count, per-tier counts (metadata.tier = public price-book
  #       key), MRR from each item's price amount normalized to monthly.
  #   GET /v1/balance_transactions?created[gte]=<month start>&limit=100
  #     → gross collected this month (positive charge/payment amounts).
  # Degrade to "unavailable" on any fetch failure — a Stripe outage must not
  # publish half-numbers.
  if ! fetch_pages /v1/subscriptions "status=active" subs ||
     ! fetch_pages /v1/balance_transactions "created[gte]=$month_start" bal; then
    books_unavailable "$out" "stripe unreachable"
    return
  fi

  # Aggregate with sqlite json_each — never per-object output, only SUM/COUNT/
  # GROUP BY. Per-payer fields (ids, customer, created) die inside this query.
  {
    echo "CREATE TABLE subs(j TEXT);"
    echo "CREATE TABLE bal(j TEXT);"
    local f
    for f in "$TMP"/subs-*.json; do
      echo "INSERT INTO subs SELECT value FROM json_each(readfile('$f'), '\$.data');"
    done
    for f in "$TMP"/bal-*.json; do
      echo "INSERT INTO bal SELECT value FROM json_each(readfile('$f'), '\$.data');"
    done
    # MRR: unit_amount × quantity per item, normalized to a month. EUR items
    # only (the price book is EUR; mixing currencies without FX would lie).
    # Unknown intervals contribute 0 to MRR but still count as subscribers.
    cat <<SQL
SELECT json_object(
  'generated_at', '$now',
  'available', json('true'),
  'currency', 'eur',
  'month', '$month',
  'subscriptions', json_object(
    'active', (SELECT COUNT(*) FROM subs),
    'by_tier', (SELECT COALESCE(json_group_array(json_object('tier', tier, 'count', c)), json('[]'))
                FROM (SELECT COALESCE(NULLIF(json_extract(j,'\$.metadata.tier'),''),'other') AS tier,
                             COUNT(*) AS c
                      FROM subs GROUP BY tier ORDER BY c DESC, tier))),
  'mrr_cents', CAST(ROUND(COALESCE((
    SELECT SUM(
      json_extract(i.value,'\$.price.unit_amount')
      * COALESCE(json_extract(i.value,'\$.quantity'),1)
      * (CASE json_extract(i.value,'\$.price.recurring.interval')
           WHEN 'month' THEN 1.0
           WHEN 'year'  THEN 1.0/12.0
           WHEN 'week'  THEN 52.0/12.0
           WHEN 'day'   THEN 365.0/12.0
           ELSE 0 END)
      / COALESCE(json_extract(i.value,'\$.price.recurring.interval_count'),1))
    FROM subs s, json_each(s.j, '\$.items.data') i
    WHERE json_extract(i.value,'\$.price.currency')='eur'), 0)) AS INTEGER),
  'collected_month_cents', CAST(COALESCE((
    SELECT SUM(json_extract(b.j,'\$.amount')) FROM bal b
    WHERE json_extract(b.j,'\$.type') IN ('charge','payment')
      AND json_extract(b.j,'\$.currency')='eur'
      AND json_extract(b.j,'\$.amount') > 0), 0) AS INTEGER));
SQL
  } | sqlite3 :memory: > "$out"
}

# ---- upload ------------------------------------------------------------------

upload() { # file key content-type cache-control
  aws s3 cp "$1" "s3://$BUCKET/$2" --region "$REGION" \
    --content-type "$3" --cache-control "$4" --no-progress >/dev/null
}

publish() {
  command -v aws >/dev/null 2>&1 || { echo "aws CLI missing (apt install awscli)" >&2; exit 1; }
  # Creds for the scoped status-publisher IAM user (never in tofu state; mint
  # by hand per infra/prod/status.tf). The unit injects them via
  # EnvironmentFile; a manual run sources the same file.
  if [ -z "${AWS_ACCESS_KEY_ID:-}" ] && [ -f "$STATUS_ENV" ]; then
    set -a; . "$STATUS_ENV"; set +a
  fi

  build_fleet "$TMP/fleet.json"
  build_books "$TMP/books.json"

  # JSONs: short cache so "as of" stays honest at the 5-minute cadence.
  upload "$TMP/fleet.json" fleet.json "application/json" "max-age=60"
  upload "$TMP/books.json" books.json "application/json" "max-age=60"

  # The viewer pages + brand mark (from web/status/, staged on the box).
  # Re-uploading tiny idempotent files every run self-heals a missed copy.
  if [ -d "$PAGES_DIR" ]; then
    [ -f "$PAGES_DIR/index.html" ]   && upload "$PAGES_DIR/index.html"   index.html   "text/html; charset=utf-8" "max-age=300"
    [ -f "$PAGES_DIR/books.html" ]   && upload "$PAGES_DIR/books.html"   books.html   "text/html; charset=utf-8" "max-age=300"
    [ -f "$PAGES_DIR/icon-192.png" ] && upload "$PAGES_DIR/icon-192.png" icon-192.png "image/png" "max-age=86400"
  else
    echo "warning: $PAGES_DIR missing — JSONs published, pages skipped (copy web/status/* there)" >&2
  fi
  echo "published to s3://$BUCKET (fleet + books, $(now_iso))"
}

# ---- install (root) ----------------------------------------------------------

install_units() {
  [ "$(id -u)" = 0 ] || { echo "install needs root (writes systemd units)" >&2; exit 1; }
  [ -f "$STATUS_ENV" ] || { echo "missing $STATUS_ENV (AWS creds for status-publisher) — mint per infra/prod/status.tf" >&2; exit 1; }

  if [ "$(readlink -f "$0" 2>/dev/null || echo "$0")" != "$SELF" ]; then
    cp "$0" "$SELF" && chmod 0755 "$SELF"
  fi
  mkdir -p "$PAGES_DIR"

  # Same hardening posture as the litestream unit. ReadWritePaths=/data is
  # required even though we only SELECT: WAL readers take shared-memory locks
  # (writes to the -shm file), so a read-only /data breaks registry reads.
  cat > "$UNIT" <<'EOF'
[Unit]
Description=Eleven public status publish (fleet + books aggregates)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=lchat
Group=lchat
SupplementaryGroups=systemd-journal
EnvironmentFile=/data/status.env
ExecStart=/opt/lchat/status-publish.sh
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/data
ProtectHome=true
PrivateTmp=true
MemoryMax=256M
EOF

  # Persistent=false on purpose: a missed run's output is superseded by the
  # next one five minutes later — catch-up publishes are pure noise.
  cat > "$TIMER" <<'EOF'
[Unit]
Description=Eleven public status publish — every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
RandomizedDelaySec=20
Persistent=false

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now lchat-status.timer
  echo "installed — verify with: systemctl list-timers lchat-status.timer; journalctl -u lchat-status -n 20"
  echo "remember: copy web/status/{index.html,books.html,icon-192.png} to $PAGES_DIR"
}

# ---- dry-run: self-constructed fixtures, real aggregation code ----------------

dry_run() {
  local outdir=$1
  mkdir -p "$outdir"
  DRY_RUN=1
  FIXDIR="$TMP/fixtures"
  mkdir -p "$FIXDIR"
  REGISTRY_DB="$FIXDIR/registry.db"
  CLOUD_ENV="$FIXDIR/cloud.env"

  # A fake registry: 6 instances (2 systemd-managed, 4 hibernating of which 2
  # are awake), 2 service rows (must not count as instances), 3 versions.
  sqlite3 "$REGISTRY_DB" <<'SQL'
CREATE TABLE routes (
  host TEXT PRIMARY KEY, kind TEXT NOT NULL, socket TEXT NOT NULL,
  version TEXT NOT NULL DEFAULT '', hibernate INTEGER NOT NULL DEFAULT 0
);
INSERT INTO routes VALUES
  ('alpha.example',   'instance', '/run/lchat/alpha.example.sock',   'v100', 0),
  ('bravo.example',   'instance', '/run/lchat/bravo.example.sock',   'v100', 0),
  ('charlie.example', 'instance', '/run/lchat/charlie.example.sock', 'v100', 1),
  ('delta.example',   'instance', '/run/lchat/delta.example.sock',   'v101', 1),
  ('echo.example',    'instance', '/run/lchat/echo.example.sock',    'v101', 1),
  ('foxtrot.example', 'instance', '/run/lchat/foxtrot.example.sock', '',     1),
  ('home.example',    'service',  '/run/lchat/home.sock',            '',     0),
  ('push.example',    'service',  '/run/lchat/push.sock',            '',     0);
SQL

  # ss -xlH shape: charlie + delta listening (awake), echo + foxtrot not.
  cat > "$FIXDIR/listening.txt" <<'EOF'
u_str LISTEN 0 4096 /run/lchat/alpha.example.sock 12001 * 0
u_str LISTEN 0 4096 /run/lchat/bravo.example.sock 12002 * 0
u_str LISTEN 0 4096 /run/lchat/charlie.example.sock 12003 * 0
u_str LISTEN 0 4096 /run/lchat/delta.example.sock 12004 * 0
EOF
  printf '%s\n' lchat-home lchat-push lchat-cloud lchat-litestream > "$FIXDIR/active-units.txt"  # connect down on purpose
  echo 42 > "$FIXDIR/replication-lag.txt"

  # STATUS_DRY_BOOKS=unavailable exercises the degraded books path (no key).
  if [ "${STATUS_DRY_BOOKS:-}" = unavailable ]; then
    : > "$FIXDIR/cloud.env"
  else
    echo "LCHAT_STRIPE_SECRET_KEY=sk_test_dryrun_not_a_real_key" > "$FIXDIR/cloud.env"
  fi

  # Two subscription pages (exercises pagination) + one balance page. Shapes
  # follow Stripe's list envelope; per-payer fields present in the fixture
  # (ids, customer) must NOT survive into books.json — that's the test.
  cat > "$FIXDIR/stripe-subs-1.json" <<'EOF'
{"object":"list","has_more":true,"data":[
 {"id":"sub_fixture_a","customer":"cus_fixture_a","status":"active","metadata":{"tier":"friends","space_id":"7"},
  "items":{"data":[{"quantity":1,"price":{"unit_amount":400,"currency":"eur","recurring":{"interval":"month","interval_count":1}}}]}},
 {"id":"sub_fixture_b","customer":"cus_fixture_b","status":"active","metadata":{"tier":"family","space_id":"9"},
  "items":{"data":[{"quantity":1,"price":{"unit_amount":800,"currency":"eur","recurring":{"interval":"month","interval_count":1}}}]}}
]}
EOF
  cat > "$FIXDIR/stripe-subs-2.json" <<'EOF'
{"object":"list","has_more":false,"data":[
 {"id":"sub_fixture_c","customer":"cus_fixture_c","status":"active","metadata":{"tier":"friends","space_id":"12"},
  "items":{"data":[{"quantity":1,"price":{"unit_amount":4800,"currency":"eur","recurring":{"interval":"year","interval_count":1}}}]}}
]}
EOF
  cat > "$FIXDIR/stripe-bal-1.json" <<'EOF'
{"object":"list","has_more":false,"data":[
 {"id":"txn_fixture_1","type":"charge","amount":400,"currency":"eur","created":1751328000},
 {"id":"txn_fixture_2","type":"charge","amount":800,"currency":"eur","created":1751414400},
 {"id":"txn_fixture_3","type":"refund","amount":-400,"currency":"eur","created":1751500800},
 {"id":"txn_fixture_4","type":"payout","amount":-1200,"currency":"eur","created":1751587200}
]}
EOF

  build_fleet "$outdir/fleet.json"
  build_books "$outdir/books.json"

  # Self-checks: valid JSON, and no per-payer fixture value leaked through.
  sqj "SELECT CASE WHEN json_valid(readfile('$outdir/fleet.json')) AND json_valid(readfile('$outdir/books.json')) THEN 'ok' ELSE 'INVALID' END" \
    | grep -qx ok || { echo "dry-run: output is not valid JSON" >&2; exit 1; }
  if grep -qE 'sub_fixture|cus_fixture|txn_fixture|\.example' "$outdir/fleet.json" "$outdir/books.json"; then
    echo "dry-run: PRIVACY LEAK — a per-payer id or hostname reached the output" >&2
    exit 1
  fi
  echo "--- fleet.json ---";  cat "$outdir/fleet.json"
  echo "--- books.json ---";  cat "$outdir/books.json"
  echo "dry-run ok: valid JSON, no hostnames, no per-payer fields"
}

case "${1:-}" in
  install)   install_units ;;
  --dry-run) [ -n "${2:-}" ] || { echo "usage: $0 --dry-run <outdir>" >&2; exit 1; }
             dry_run "$2" ;;
  "")        publish ;;
  *)         echo "usage: $0 [install | --dry-run <outdir>]" >&2; exit 1 ;;
esac
