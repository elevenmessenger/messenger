#!/usr/bin/env bash
# 🤖 ops native — mint the iPhone and Mac apps in one command, off main.
#
#   ./deploy/ops native [--version X.Y.Z] [--build N] [--only ios|mac] [--external] [--dry-run]
#
# Before this verb a mint was: pick a version and a build number by hand (and
# get the build wrong — Sparkle silently ignores a build at or below the live
# head), export three keys from two password managers into files, set four
# env vars, remember that notes paths must be absolute, run two scripts in the
# right order, and hope xcode-select pointed at a usable Xcode. This does all
# of it and asks only for the Bitwarden master password.
#
# What it decides for you, and how to override each:
#   version  next patch after the live appcast's newest (0.9.12 -> 0.9.13);
#            --version for a minor/major bump.
#   build    one past the higher of the live appcast's head and App Store
#            Connect's highest build, so both apps share one number. --build
#            pins it — e.g. the Mac catching up to an iPhone build already
#            uploaded (--only mac --version 0.9.14 --build 28); still refused
#            unless it is above the live appcast's head (Sparkle would ignore it).
#   notes    changelog/*-native-<X-Y-Z>.md — the entry the mint PR lands
#            (AGENTS.md § Conventions). Missing entry = refusal: land it first.
#   order    iPhone first, then Mac (AGENTS.md: iOS comes first).
#   keys     the login KEYCHAIN first — so an AI session on this machine can
#            mint with nobody at the keyboard: Sparkle's own item (where
#            generate_keys put it), and the App Store Connect key stored once
#            with `ops native store-asc-key`. Then Bitwarden
#            (deploy/vault-items.sh). Pre-set env wins over both:
#            LCHAT_ASC_KEY_PATH/_KEY_ID/_ISSUER_ID and LCHAT_SPARKLE_KEY_FILE.
#
#   ./deploy/ops native preview
#            a notarized "Eleven Preview" Mac build of the CURRENT commit (any
#            branch, pushed + clean), published as a prerelease on the private
#            repo — for trying unmerged work on another Mac. ios/preview-mac.sh.
#
#   ./deploy/ops native review-notes show | set --link-file <path>
#            what Apple's beta reviewers read: the words are
#            ios/testflight-review-notes.txt, and the join link that lets a
#            reviewer in comes from a private file (it's never printed).
#
#   ./deploy/ops native submit --version X.Y.Z --build N
#            send a build that's already on TestFlight to the outside testers:
#            testers' notes, their group, Apple's beta review. Check
#            review-notes first.
#
#   ./deploy/ops native store-asc-key --p8 <AuthKey.p8|-> --key-id <id> --issuer <uuid>
#            one time: put the App Store Connect key in the login keychain
#            (base64 of the PEM; key id as the account, issuer id as the comment).
#   xcode    DEVELOPER_DIR, else /Applications/Xcode.app when xcode-select
#            points at the Command Line Tools (which can't build apps). A
#            beta Xcode can't upload to TestFlight, so it's never picked.
#
# The two scripts it drives — ios/release-ios.sh and ios/release-mac.sh —
# still work on their own; this verb only removes the ceremony around them.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
# shellcheck source=deploy/bw-lib.sh
. "$here/bw-lib.sh"
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

RELEASES_REPO="${LCHAT_RELEASES_REPO:-elevenmessenger/releases}"

usage() {
  sed -n '3,4p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

ASC_SERVICE="${LCHAT_ASC_KEYCHAIN_SERVICE:-eleven-asc-api-key}"   # the login-keychain item ops native reads

if [ "${1:-}" = store-asc-key ]; then
  shift; p8="" kid="" iss=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --p8) p8="${2:-}"; shift 2 ;;
      --key-id) kid="${2:-}"; shift 2 ;;
      --issuer) iss="${2:-}"; shift 2 ;;
      *) echo "ops native store-asc-key: unknown argument $1" >&2; exit 2 ;;
    esac
  done
  [ -n "$p8" ] && [ -n "$kid" ] && [ -n "$iss" ] \
    || { echo "usage: ops native store-asc-key --p8 <AuthKey.p8|-> --key-id <id> --issuer <uuid>" >&2; exit 2; }
  pem="$(if [ "$p8" = - ]; then cat; else cat "$p8"; fi)"
  printf '%s' "$pem" | grep -q 'BEGIN PRIVATE KEY' || { echo "ops native: that isn't a .p8 PEM" >&2; exit 1; }
  # -U updates in place; -T lets /usr/bin/security (what ops native reads
  # with) use it without a dialog. Base64 keeps the PEM's newlines intact.
  security add-generic-password -U -s "$ASC_SERVICE" -a "$kid" -j "$iss" \
    -l "Eleven App Store Connect API key" -T /usr/bin/security \
    -w "$(printf '%s' "$pem" | base64)"
  unset pem
  echo "ops native: App Store Connect key $kid stored in the login keychain ($ASC_SERVICE)"
  exit 0
fi

VERSION="" BUILD_PIN="" ONLY="" EXTERNAL="" DRY="" PREVIEW=""
# 🤖 preview: the keys + signing profile below, none of the release ceremony
# (main-only, numbers, notes) — then ios/preview-mac.sh.
if [ "${1:-}" = preview ]; then PREVIEW=1; ONLY=mac; shift; fi
# 🤖 review-notes and submit talk to App Store Connect and build nothing, so
# they need its key and none of the checks around a build.
ASC_ONLY=""
if [ "${1:-}" = review-notes ]; then ASC_ONLY=notes; shift; NOTES_ARGS=("$@"); set --; fi
if [ "${1:-}" = submit ]; then ASC_ONLY=submit; shift; fi
[ -z "$ASC_ONLY" ] || ONLY=ios
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:-}"; shift 2 ;;
    --build) BUILD_PIN="${2:-}"; shift 2 ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --external) EXTERNAL="--external"; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage ;;
    *) echo "ops native: unknown argument $1" >&2; usage ;;
  esac
done
case "$ONLY" in ""|ios|mac) ;; *) echo "ops native: --only takes ios or mac" >&2; exit 2 ;; esac
[ -z "$EXTERNAL" ] || [ "$ONLY" != mac ] || { echo "ops native: --external is an iPhone (TestFlight) flag" >&2; exit 2; }

die() { echo "ops native: $*" >&2; exit 1; }

# ── main only ────────────────────────────────────────────────────────────────
# A shipped build must match the repo (AGENTS.md § TestFlight) — same rule
# and same check as `ops publish`.
if [ -z "$PREVIEW$ASC_ONLY" ]; then
git -C "$root" fetch -q origin main 2>/dev/null \
  || echo "ops native: warning: could not fetch origin/main — checking against the last-known ref" >&2
[ "$(git -C "$root" rev-parse HEAD)" = "$(git -C "$root" rev-parse origin/main)" ] \
  || die "HEAD is not origin/main — mint from an up-to-date, clean main (git switch main && git pull)"
[ -z "$(git -C "$root" status --porcelain)" ] || die "working tree is dirty — mint from a clean main"
fi

# ── xcode ────────────────────────────────────────────────────────────────────
if [ -z "$ASC_ONLY" ]; then
if [ -z "${DEVELOPER_DIR:-}" ]; then
  case "$(xcode-select -p 2>/dev/null)" in
    *CommandLineTools*|"")
      [ -d /Applications/Xcode.app ] || die "xcode-select points at the Command Line Tools and /Applications/Xcode.app is missing — install stable Xcode, or set DEVELOPER_DIR"
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ;;
  esac
fi
if [ "$ONLY" != mac ] && ! xcodebuild -showsdks 2>/dev/null | grep -q iphoneos; then
  die "this Xcode has no iOS platform — run: xcodebuild -downloadPlatform iOS"
fi
command -v gh >/dev/null || die "gh is required"
command -v node >/dev/null || die "node is required"
[ "$ONLY" = ios ] || [ -n "$PREVIEW" ] || command -v dmgbuild >/dev/null || die "dmgbuild is required: pip install dmgbuild"
fi

# ── keys ─────────────────────────────────────────────────────────────────────
# Written to a 0700 tmpdir wiped on exit: xcodebuild, notarytool and
# Sparkle's tools only take key FILES. Nothing lands anywhere that outlives
# the run, and nothing rides argv.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

bw_item() {  # $1 = item name → the item's JSON on stdout (unlocking if needed)
  local out
  out="$(bw_run 30 get item "$1" 2>/dev/null || true)"
  if [ -z "$out" ] && [ -z "${BW_SESSION:-}" ]; then
    echo "ops native: unlocking Bitwarden…" >&2
    BW_SESSION="$(bw_unlock_session)" && export BW_SESSION || die "couldn't unlock Bitwarden (or set the key env vars yourself — see the header)"
    out="$(bw_run 30 get item "$1" 2>/dev/null || true)"
  fi
  [ -n "$out" ] || die "couldn't read '$1' from Bitwarden — run 'bw sync' and retry"
  printf '%s' "$out"
}
field() { jq -r --arg n "$1" '.fields[]? | select(.name == $n).value' ; }

# keychain_attr <service> <attr>: a non-secret attribute of a login-keychain
# item ("acct", "icmt"), never its password.
keychain_attr() {
  security find-generic-password -s "$1" 2>/dev/null \
    | sed -n "s/^ *\"$2\"<blob>=\"\(.*\)\"\$/\1/p" | head -1
}

if [ -z "${LCHAT_ASC_KEY_PATH:-}" ] && security find-generic-password -s "$ASC_SERVICE" >/dev/null 2>&1; then
  { security find-generic-password -s "$ASC_SERVICE" -w | base64 -D; echo; } > "$TMP/asc.p8"
  grep -q 'BEGIN PRIVATE KEY' "$TMP/asc.p8" || die "the keychain's $ASC_SERVICE item isn't a base64 .p8 — re-run ops native store-asc-key"
  LCHAT_ASC_KEY_ID="$(keychain_attr "$ASC_SERVICE" acct)"
  LCHAT_ASC_ISSUER_ID="$(keychain_attr "$ASC_SERVICE" icmt)"
  [ -n "$LCHAT_ASC_KEY_ID" ] && [ -n "$LCHAT_ASC_ISSUER_ID" ] || die "the keychain's $ASC_SERVICE item lacks its key id (account) or issuer (comment) — re-run ops native store-asc-key"
  export LCHAT_ASC_KEY_PATH="$TMP/asc.p8" LCHAT_ASC_KEY_ID LCHAT_ASC_ISSUER_ID
  echo "ops native: App Store Connect key from the login keychain" >&2
fi
if [ -z "${LCHAT_ASC_KEY_PATH:-}" ]; then
  command -v bw >/dev/null && command -v jq >/dev/null \
    || die "set LCHAT_ASC_KEY_PATH/_KEY_ID/_ISSUER_ID, or install bw + jq to read them from Bitwarden"
  asc="$(bw_item "$BW_ITEM_ASC_KEY")"
  printf '%s\n' "$(printf '%s' "$asc" | jq -r '.notes // empty')" > "$TMP/asc.p8"
  if ! grep -q 'BEGIN PRIVATE KEY' "$TMP/asc.p8"; then
    # Not in the notes: an attached AuthKey_*.p8, the shape the key arrived
    # in from App Store Connect.
    att="$(printf '%s' "$asc" | jq -r '[.attachments[]? | select(.fileName | endswith(".p8"))][0].id // empty')"
    [ -n "$att" ] && bw_run 60 get attachment "$att" --itemid "$(printf '%s' "$asc" | jq -r .id)" --output "$TMP/asc.p8" >/dev/null 2>&1 || true
  fi
  grep -q 'BEGIN PRIVATE KEY' "$TMP/asc.p8" 2>/dev/null \
    || die "'$BW_ITEM_ASC_KEY': no .p8 PEM in its notes or attachments — easiest: ops native store-asc-key (the keychain)"
  LCHAT_ASC_KEY_ID="$(printf '%s' "$asc" | field key_id)"
  # An attached AuthKey_<ID>.p8 names its own key id.
  [ -n "$LCHAT_ASC_KEY_ID" ] || LCHAT_ASC_KEY_ID="$(printf '%s' "$asc" | jq -r '[.attachments[]?.fileName | select(test("^AuthKey_.*\\.p8$"))][0] // empty' | sed 's/^AuthKey_//; s/\.p8$//')"
  LCHAT_ASC_ISSUER_ID="$(printf '%s' "$asc" | field issuer_id)"
  [ -n "$LCHAT_ASC_KEY_ID" ] && [ -n "$LCHAT_ASC_ISSUER_ID" ] \
    || die "'$BW_ITEM_ASC_KEY': needs custom fields key_id and issuer_id (deploy/vault-items.sh)"
  export LCHAT_ASC_KEY_PATH="$TMP/asc.p8" LCHAT_ASC_KEY_ID LCHAT_ASC_ISSUER_ID
fi
case "$ASC_ONLY" in
  notes) node "$root/ios/asc-review-notes.mjs" "${NOTES_ARGS[@]}"; exit 0 ;;
  submit)
    [ -n "$VERSION" ] && [ -n "$BUILD_PIN" ] || die "usage: ops native submit --version X.Y.Z --build N"
    notes="$(ls "$root"/changelog/*-native-"$(printf '%s' "$VERSION" | tr . -)".md 2>/dev/null | tail -1 || true)"
    [ -n "$notes" ] || die "no changelog entry for $VERSION"
    LCHAT_RELEASE_NOTES_MD="$notes" node "$root/ios/asc-testflight.mjs" "$VERSION" "$BUILD_PIN" --external
    exit 0 ;;
esac
# Sparkle: release-mac.sh signs from the login keychain on its own when no
# key file is set, so Bitwarden is only the fallback for a Mac without it.
if [ "$ONLY" != ios ] && [ -z "$PREVIEW" ] && [ -z "${LCHAT_SPARKLE_KEY_FILE:-}" ] \
   && ! security find-generic-password -s "https://sparkle-project.org" -a ed25519 >/dev/null 2>&1; then
  command -v bw >/dev/null && command -v jq >/dev/null \
    || die "set LCHAT_SPARKLE_KEY_FILE, or install bw + jq to read it from Bitwarden"
  bw_item "$BW_ITEM_SPARKLE_KEY" | jq -r '.login.password // empty' > "$TMP/sparkle.key"
  [ -s "$TMP/sparkle.key" ] && [ "$(wc -c < "$TMP/sparkle.key")" -gt 40 ] \
    || die "'$BW_ITEM_SPARKLE_KEY': no key in its password slot (deploy/vault-items.sh)"
  export LCHAT_SPARKLE_KEY_FILE="$TMP/sparkle.key"
fi

# ── Mac signing profile ──────────────────────────────────────────────────────
# A Developer ID export can't cloud-mint its profile from an API key (Account
# Holder only), so release-mac.sh needs an INSTALLED one by name. Find it the
# way a person would: the unexpired Developer ID profile for the Mac bundle in
# Xcode's profile folder. LCHAT_MAC_SIGNING_PROFILE wins when set.
if [ "$ONLY" != ios ] && [ -z "${LCHAT_MAC_SIGNING_PROFILE:-}" ]; then
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.provisionprofile; do
    [ -f "$f" ] || continue
    plist="$(security cms -D -i "$f" 2>/dev/null)" || continue
    name="$(printf '%s' "$plist" | plutil -extract Name raw - 2>/dev/null || true)"
    appid="$(printf '%s' "$plist" | plutil -extract 'Entitlements.com\.apple\.application-identifier' raw - 2>/dev/null || true)"
    exp="$(printf '%s' "$plist" | plutil -extract ExpirationDate raw - 2>/dev/null || true)"
    case "$name" in *"Developer ID"*) ;; *) continue ;; esac
    [ "$appid" = "J5NDF5PCD8.com.elevenmessenger.messenger.mac" ] && [[ "$exp" > "$now" ]] || continue
    export LCHAT_MAC_SIGNING_PROFILE="$name"
    break
  done
  [ -n "${LCHAT_MAC_SIGNING_PROFILE:-}" ] \
    || die "no installed Developer ID profile for com.elevenmessenger.messenger.mac — mint one (release-mac.sh header) or set LCHAT_MAC_SIGNING_PROFILE"
fi

if [ -n "$PREVIEW" ]; then
  "$root/ios/preview-mac.sh"
  exit 0
fi

# ── version + build ──────────────────────────────────────────────────────────
gh release download -R "$RELEASES_REPO" -p appcast.xml -O "$TMP/appcast.xml" 2>/dev/null \
  || die "couldn't download the live appcast from $RELEASES_REPO"
# The item with the highest build (sparkle:version) and its marketing version,
# as "<build> <version>"; "0 " for an empty feed.
live="$(python3 - "$TMP/appcast.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
best = (0, "")
for item in ET.parse(sys.argv[1]).getroot().iter("item"):
    b = item.findtext(S + "version") or ""
    if b.isdigit() and int(b) > best[0]:
        best = (int(b), item.findtext(S + "shortVersionString") or "")
print(best[0], best[1])
PY
)" || die "couldn't parse the live appcast"
mac_build="${live%% *}"; mac_version="${live#* }"
asc_build="$(node "$root/ios/asc-latest-build.mjs")" || die "couldn't read App Store Connect's latest build"
BUILD=$(( (mac_build > asc_build ? mac_build : asc_build) + 1 ))
if [ -n "$BUILD_PIN" ]; then
  printf '%s' "$BUILD_PIN" | grep -Eq '^[0-9]+$' || die "--build takes a number"
  [ "$BUILD_PIN" -gt "$mac_build" ] || [ "$ONLY" = ios ] || die "build $BUILD_PIN is not above the live Mac appcast's head ($mac_build) — Sparkle would ignore it"
  BUILD="$BUILD_PIN"
fi

if [ -z "$VERSION" ]; then
  [ -n "$mac_version" ] || die "couldn't read the live appcast's version — pass --version X.Y.Z"
  IFS=. read -r ma mi pa <<< "$mac_version"
  VERSION="$ma.$mi.$((pa + 1))"
fi
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "version must be X.Y.Z (Apple caps it at three numbers), got $VERSION"

# ── notes ────────────────────────────────────────────────────────────────────
notes="$(ls "$root"/changelog/*-native-"$(printf '%s' "$VERSION" | tr . -)".md 2>/dev/null | tail -1 || true)"
[ -n "$notes" ] || die "no changelog entry for $VERSION — land changelog/<date>-native-$(printf '%s' "$VERSION" | tr . -).md on main first (the mint PR's one file), then re-run"
# The Mac's in-app "What's new" wants HTML: one <p> per paragraph, escaped,
# minus the leading 🤖 authorship marker (it's for repo readers, not members).
python3 - "$notes" > "$TMP/notes.html" <<'PY'
import html, sys
text = open(sys.argv[1], encoding="utf-8").read().strip()
if text.startswith("🤖"):
    text = text[len("🤖"):].lstrip()
paras = [" ".join(p.split()) for p in text.split("\n\n") if p.strip()]
print("\n".join(f"<p>{html.escape(p)}</p>" for p in paras))
PY
export LCHAT_RELEASE_NOTES_MD="$notes" LCHAT_RELEASE_NOTES_HTML="$TMP/notes.html"

echo "ops native: Eleven $VERSION ($BUILD) from $(git -C "$root" rev-parse --short HEAD)"
echo "  live Mac: ${mac_version:-none} ($mac_build) · App Store Connect build: $asc_build"
echo "  notes:    ${notes#"$root/"}"
echo "  apps:     ${ONLY:-ios + mac}${EXTERNAL:+ (iPhone to external testers + beta review)}"
echo "  xcode:    ${DEVELOPER_DIR:-$(xcode-select -p)}"
[ "$ONLY" = ios ] || echo "  profile:  $LCHAT_MAC_SIGNING_PROFILE"
if [ -n "$DRY" ]; then
  echo "ops native: --dry-run — stopping before any build"
  exit 0
fi

# ── mint ─────────────────────────────────────────────────────────────────────
if [ "$ONLY" != mac ]; then
  "$root/ios/release-ios.sh" "$VERSION" "$BUILD" $EXTERNAL
fi
if [ "$ONLY" != ios ]; then
  "$root/ios/release-mac.sh" "$VERSION" "$BUILD"
fi
echo "ops native: minted $VERSION ($BUILD)."
