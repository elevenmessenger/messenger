#!/usr/bin/env bash
# 🤖 Runs all four client library test suites, then live cross-language
# checks: Python, Ruby and Node each seal a fresh blob to the interop
# vector's public key and every OTHER language — including the Go reference —
# must open it. The Go→each direction is already pinned by the committed
# vector (test/interop/seal-vector.json was sealed by the server's crypto.go
# and every suite here opens it).
set -euo pipefail
cd "$(dirname "$0")"

echo "== go =="
(cd go && go test ./...)
echo "== node =="
node --test js/jelly.test.mjs
echo "== python =="
python3 python/test_jelly_client.py
echo "== ruby =="
ruby ruby/test_jelly_client.rb

echo "== cross-language =="
VECTOR=../test/interop/seal-vector.json
PUB=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['pub'])" "$VECTOR")
PRIV=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['privPkcs8'])" "$VECTOR")
PT='cross-language seal 🎏'

seal_with() { # $1 sealer → sealed blob on stdout
  case "$1" in
    python) printf '%s' "$PT" | python3 python/jelly_client.py seal "$PUB" ;;
    ruby)   printf '%s' "$PT" | ruby ruby/jelly_client.rb seal "$PUB" ;;
    node)   printf '%s' "$PT" | node js/jelly.mjs seal "$PUB" ;;
  esac
}

open_with() { # $1 opener, $2 sealed blob — fails the script on mismatch
  local got
  case "$1" in
    python) got=$(python3 python/jelly_client.py open "$PRIV" "$2") ;;
    ruby)   got=$(ruby ruby/jelly_client.rb open "$PRIV" "$2") ;;
    node)   got=$(node js/jelly.mjs open "$PRIV" "$2") ;;
    go)     (cd go && JELLY_XLANG_SEALED="$2" JELLY_XLANG_PLAINTEXT="$PT" \
               go test -run TestOpenCrossLanguageSeal . >/dev/null)
            return ;;
  esac
  if [ "$got" != "$PT" ]; then
    echo "FAIL: $1 opened the wrong plaintext: $got" >&2
    exit 1
  fi
}

for sealer in python ruby node; do
  sealed=$(seal_with "$sealer")
  for opener in python ruby node go; do
    [ "$opener" = "$sealer" ] && continue
    open_with "$opener" "$sealed"
    echo "  $sealer → $opener ok"
  done
done

echo "all client suites + cross-language checks passed"
