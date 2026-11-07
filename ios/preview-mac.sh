#!/usr/bin/env bash
# 🤖 A notarized "Eleven Preview" Mac build of the CURRENT commit — any
# branch — for trying unmerged work on another Mac (the Air) without
# replacing anyone's real app with a Debug build.
#
#   ./deploy/ops native preview        (finds the keys + signing profile, runs this)
#   ios/preview-mac.sh                 (if you've set the env below yourself)
#
# What makes it a preview:
#   - Release configuration (judge real speed — Debug SwiftUI is far slower)
#     compiled with PREVIEW, which turns on the Debug menu and the switches
#     in it (e.g. Debug ▸ Message list).
#   - Named "Eleven Preview" with the green dev icon, Sparkle's automatic
#     checks off — it never updates itself into the stable app.
#   - Published as a PRERELEASE on the private messenger repo (tag
#     mac-preview-<sha>), never on the public releases feed members update
#     from. Download: gh release download mac-preview-<sha> -R
#     elevenmessenger/messenger, or the repo's Releases page.
#
# It keeps the real app's bundle id, so it signs with the existing Developer
# ID profile and sees the same signed-in spaces — and so it IS the same app to
# macOS: quit Eleven before opening Eleven Preview, and back. (A separate
# identity needs its own App ID + Developer ID profile, which only the
# account holder can mint.)
#
# Env (ops native preview fills these from the login keychain):
#   LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID   notarization
#   LCHAT_MAC_SIGNING_PROFILE   name of the installed Developer ID profile
#   LCHAT_PREVIEW_REPO          default elevenmessenger/messenger
set -euo pipefail

: "${LCHAT_ASC_KEY_PATH:?LCHAT_ASC_KEY_PATH is required (ASC API key .p8 path)}"
: "${LCHAT_ASC_KEY_ID:?LCHAT_ASC_KEY_ID is required}"
: "${LCHAT_ASC_ISSUER_ID:?LCHAT_ASC_ISSUER_ID is required}"
: "${LCHAT_MAC_SIGNING_PROFILE:?LCHAT_MAC_SIGNING_PROFILE is required (installed Developer ID profile name)}"
PREVIEW_REPO="${LCHAT_PREVIEW_REPO:-elevenmessenger/messenger}"
TEAM_ID="J5NDF5PCD8"
APP_NAME="Eleven Preview"
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" # the embedded CLI's go build

REPO="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$REPO/ios"
# A preview must be reproducible from a commit someone can look at.
[ -z "$(git -C "$REPO" status --porcelain -- . ':!ios/LChatCore/Package.resolved')" ] \
  || { echo "error: working tree is dirty — commit (and push) first" >&2; exit 1; }
SHA="$(git -C "$REPO" rev-parse --short=9 HEAD)"
BRANCH="$(git -C "$REPO" rev-parse --abbrev-ref HEAD)"
git -C "$REPO" branch -r --contains HEAD | grep -q . \
  || { echo "error: $SHA isn't on any pushed branch — push it first" >&2; exit 1; }
TAG="mac-preview-$SHA"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ASC_AUTH=(-authenticationKeyPath "$LCHAT_ASC_KEY_PATH" -authenticationKeyID "$LCHAT_ASC_KEY_ID" -authenticationKeyIssuerID "$LCHAT_ASC_ISSUER_ID")
NOTARY_AUTH=(--key "$LCHAT_ASC_KEY_PATH" --key-id "$LCHAT_ASC_KEY_ID" --issuer "$LCHAT_ASC_ISSUER_ID")

echo "Building $APP_NAME from $BRANCH @ $SHA — Release + PREVIEW, Developer ID / notarized"
cd "$IOS"
xcodegen generate

xcodebuild archive \
  -project LChat.xcodeproj -scheme LChatMac -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$TMP/LChatMac.xcarchive" -allowProvisioningUpdates "${ASC_AUTH[@]}" \
  CODE_SIGN_STYLE=Automatic \
  LCHAT_MAC_DISPLAY_NAME="$APP_NAME" LCHAT_MAC_APPICON=AppIconDevLive \
  LCHAT_MAC_SPARKLE_AUTOCHECK=NO \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PREVIEW'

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
	<string>manual</string>
	<key>signingCertificate</key>
	<string>Developer ID Application</string>
	<key>provisioningProfiles</key>
	<dict>
		<key>com.elevenmessenger.messenger.mac</key>
		<string>$LCHAT_MAC_SIGNING_PROFILE</string>
	</dict>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$TMP/LChatMac.xcarchive" -exportPath "$TMP/export" \
  -exportOptionsPlist "$TMP/export-options.plist" -allowProvisioningUpdates "${ASC_AUTH[@]}"

APP="$TMP/export/$APP_NAME.app"
ZIP="$TMP/Eleven-Preview-$SHA.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "Notarizing $APP_NAME.app…"
xcrun notarytool submit "$ZIP" "${NOTARY_AUTH[@]}" --wait
xcrun stapler staple "$APP"
rm "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP" # re-zip with the ticket stapled

cat > "$TMP/notes.md" <<NOTES
Preview build of \`$BRANCH\` @ \`$SHA\` — not a release. Release configuration
with the Debug menu (Debug ▸ Message list switches the transcript container).

Install or update over the previous preview, in one go (quits Eleven and any
running preview first: same app identity, same spaces):

\`\`\`sh
( cd "\$(mktemp -d)" && gh release download $TAG -R $PREVIEW_REPO && ditto -x -k *.zip . && { osascript -e 'tell application id "com.elevenmessenger.messenger.mac" to quit' || true; } && sleep 1 && ditto "Eleven Preview.app" "/Applications/Eleven Preview.app" && open "/Applications/Eleven Preview.app" )
\`\`\`

\`ditto: ... Operation not permitted\` means macOS's App Management protection
refused the overwrite and left the installed app as it was: allow your terminal
under System Settings ▸ Privacy & Security ▸ App Management, restart it, and
run the command again. Or skip the command: unzip the download, quit Eleven and
drag Eleven Preview to Applications, choosing Replace.

Quit it before going back to Eleven. Sparkle's automatic checks are off, so it
never updates itself.

Built by \`ios/preview-mac.sh\`.
NOTES

gh release create "$TAG" -R "$PREVIEW_REPO" --target "$(git -C "$REPO" rev-parse HEAD)" \
  --prerelease --title "Eleven Preview — $BRANCH @ $SHA" --notes-file "$TMP/notes.md" "$ZIP"

echo
echo "✓ $APP_NAME published: $TAG"
echo "  On the other Mac:  gh release download $TAG -R $PREVIEW_REPO"
