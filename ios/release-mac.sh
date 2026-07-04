#!/usr/bin/env bash
# Build, sign, notarize, and publish a Developer ID release of the native Mac
# app (LChatMac), then regenerate and publish the Sparkle appcast that
# SUFeedURL (ios/LChatMac/Info.plist, via project.yml) points members at.
#
# messenger is a PRIVATE repo, so its own GitHub Releases aren't publicly
# downloadable — Sparkle's background update check runs unauthenticated on
# members' Macs. The DMG + appcast.xml are published to a separate PUBLIC
# repo instead (default elevenmessenger/releases); see CLAUDE.local.md.
#
# Usage: ios/release-mac.sh <marketing-version> <build-number>
#   ios/release-mac.sh 1.1 2
#
# Required env:
#   LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID
#     The App Store Connect API key already used for TestFlight uploads
#     (see CLAUDE.local.md) — notarytool accepts the same API-key auth.
#   LCHAT_SPARKLE_KEY_FILE
#     Path to the Sparkle EdDSA private key, exported once via
#     `generate_keys -x` and stored in 1Password — export it to a local file
#     before running this script (never committed, never passed on argv).
# Optional env:
#   LCHAT_RELEASES_REPO   Default elevenmessenger/releases.
set -euo pipefail

VERSION="${1:?usage: release-mac.sh <marketing-version> <build-number>}"
BUILD="${2:?usage: release-mac.sh <marketing-version> <build-number>}"
: "${LCHAT_ASC_KEY_PATH:?LCHAT_ASC_KEY_PATH is required (ASC API key .p8 path)}"
: "${LCHAT_ASC_KEY_ID:?LCHAT_ASC_KEY_ID is required}"
: "${LCHAT_ASC_ISSUER_ID:?LCHAT_ASC_ISSUER_ID is required}"
: "${LCHAT_SPARKLE_KEY_FILE:?LCHAT_SPARKLE_KEY_FILE is required (exported Sparkle EdDSA private key)}"
RELEASES_REPO="${LCHAT_RELEASES_REPO:-elevenmessenger/releases}"
TEAM_ID="J5NDF5PCD8"
APP_NAME="Eleven"
# Keep in sync with the `packages.Sparkle.exactVersion` pin in ios/project.yml
# — generate_appcast's flags are matched against this exact release's --help.
SPARKLE_VERSION="2.9.4"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$REPO/ios"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ASC_AUTH=(-authenticationKeyPath "$LCHAT_ASC_KEY_PATH" -authenticationKeyID "$LCHAT_ASC_KEY_ID" -authenticationKeyIssuerID "$LCHAT_ASC_ISSUER_ID")

echo "Building $APP_NAME $VERSION ($BUILD) — Developer ID / notarized"

cd "$IOS"
xcodegen generate

xcodebuild archive \
  -project LChat.xcodeproj -scheme LChatMac -destination 'generic/platform=macOS' \
  -archivePath "$TMP/LChatMac.xcarchive" -allowProvisioningUpdates \
  CODE_SIGN_STYLE=Automatic MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD"

# -exportOptionsPlist has no CLI flag form, so template a throwaway one.
cat > "$TMP/export-options.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>signingStyle</key>
	<string>automatic</string>
</dict>
</plist>
PLIST

# The ASC key flags are passed defensively here even though Developer ID
# signing itself needs no ASC auth — CLAUDE.local.md notes a stale Xcode
# account session can otherwise break -exportArchive outright (hit this on
# the TestFlight flow; same landmine could apply here).
xcodebuild -exportArchive -archivePath "$TMP/LChatMac.xcarchive" -exportPath "$TMP/export" \
  -exportOptionsPlist "$TMP/export-options.plist" -allowProvisioningUpdates "${ASC_AUTH[@]}"

APP="$TMP/export/$APP_NAME.app"

ditto -c -k --keepParent "$APP" "$TMP/$APP_NAME.zip"
echo "Notarizing $APP_NAME.app…"
xcrun notarytool submit "$TMP/$APP_NAME.zip" "${ASC_AUTH[@]}" --wait
xcrun stapler staple "$APP"

# Stage the DMG contents: the stapled .app + an /Applications symlink is all
# that's needed for Finder's native drag-to-install.
STAGE="$TMP/dmg-stage"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$TMP/$APP_NAME-$VERSION.dmg"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"

# Notarize + staple the DMG too, not just the .app inside it: once a member
# drags the app to /Applications and ejects the DMG, that copy carries no
# staple of its own unless the DMG's staple already covered it — without
# this, first launch falls back to an online Gatekeeper check.
echo "Notarizing $APP_NAME-$VERSION.dmg…"
xcrun notarytool submit "$DMG" "${ASC_AUTH[@]}" --wait
xcrun stapler staple "$DMG"

# generate_appcast only needs the previous appcast.xml (it preserves entries
# it can't find a local archive for) plus the newly built DMG — not every
# historical release's DMG.
APPCAST_DIR="$TMP/appcast"
mkdir -p "$APPCAST_DIR"
gh release download -R "$RELEASES_REPO" -p appcast.xml -D "$APPCAST_DIR" 2>/dev/null || \
  echo "No previous release found on $RELEASES_REPO — generating the first appcast."
cp "$DMG" "$APPCAST_DIR/"

echo "Fetching Sparkle $SPARKLE_VERSION command-line tools…"
curl -sL -o "$TMP/sparkle-tools.tar.xz" \
  "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
mkdir -p "$TMP/sparkle-tools"
tar -xJf "$TMP/sparkle-tools.tar.xz" -C "$TMP/sparkle-tools" ./bin/generate_appcast
chmod +x "$TMP/sparkle-tools/bin/generate_appcast"

"$TMP/sparkle-tools/bin/generate_appcast" \
  --ed-key-file "$LCHAT_SPARKLE_KEY_FILE" \
  --download-url-prefix "https://github.com/$RELEASES_REPO/releases/download/v$VERSION/" \
  --maximum-deltas 0 \
  "$APPCAST_DIR"

gh release create "v$VERSION" -R "$RELEASES_REPO" \
  --title "$APP_NAME $VERSION" --notes "$APP_NAME $VERSION for macOS." \
  "$APPCAST_DIR/$APP_NAME-$VERSION.dmg" "$APPCAST_DIR/appcast.xml"

echo
echo "✅ Published $APP_NAME $VERSION ($BUILD) to $RELEASES_REPO"
echo "   Members on an older build pick this up next automatic check, or"
echo "   immediately via Eleven → Check for Updates…"
