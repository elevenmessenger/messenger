#!/bin/sh

# 🤖 Xcode Cloud post-clone hook.
#
# The Xcode project is NOT committed to this repo — it is generated from
# ios/project.yml by XcodeGen (see ios/.gitignore). Xcode Cloud clones the repo
# and then expects to find ios/LChat.xcodeproj, so we regenerate it here, right
# after the clone and before dependency resolution + the build.
#
# Xcode Cloud runs this script from the ci_scripts/ directory and exports
# CI_PRIMARY_REPOSITORY_PATH pointing at the cloned checkout. Homebrew is
# preinstalled on the runners, so we install XcodeGen with it.
#
# Scope: iOS only for now (scheme "LChat"). The Mac scheme (LChatMac) pulls in
# Sparkle and an "Embed eleven CLI" step that shells out to `go build`; when we
# add Mac to Xcode Cloud this script will also need to install Go 1.25. Left out
# deliberately until then.

set -eu

echo "════════════ ci_post_clone: start ════════════"
echo "pwd                        = $(pwd)"
echo "script                     = $0"
echo "CI_PRIMARY_REPOSITORY_PATH = ${CI_PRIMARY_REPOSITORY_PATH:-<unset>}"
echo "CI_WORKSPACE               = ${CI_WORKSPACE:-<unset>}"
echo "CI_WORKSPACE_PATH          = ${CI_WORKSPACE_PATH:-<unset>}"
echo "CI_DERIVED_DATA_PATH       = ${CI_DERIVED_DATA_PATH:-<unset>}"
echo "CI_XCODE_PROJECT           = ${CI_XCODE_PROJECT:-<unset>}"
echo "CI_XCODE_SCHEME            = ${CI_XCODE_SCHEME:-<unset>}"
echo "CI_BUILD_NUMBER            = ${CI_BUILD_NUMBER:-<unset>}"

# Don't let brew spend minutes auto-updating itself/formulae on every build.
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

# Locate the repo root. Prefer the documented env var; fall back to walking up
# from this script's own directory (the working dir is ci_scripts/).
REPO="${CI_PRIMARY_REPOSITORY_PATH:-}"
if [ -z "$REPO" ]; then
  REPO="$(cd "$(dirname "$0")/.." && pwd)"
  echo "▸ CI_PRIMARY_REPOSITORY_PATH unset — derived REPO from script dir"
fi
echo "REPO = $REPO"
echo "──────── repo root listing ────────"
ls -la "$REPO" || true

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "▸ installing xcodegen via Homebrew"
  brew install xcodegen
fi
echo "xcodegen at $(command -v xcodegen) — $(xcodegen --version)"

if [ ! -f "$REPO/ios/project.yml" ]; then
  echo "✗ ERROR: $REPO/ios/project.yml not found — repo layout is not what we expect" >&2
  exit 1
fi

cd "$REPO/ios"
echo "──────── ios/ before generate ────────"
ls -la

# TestFlight rejects a re-uploaded build number, so stamp Xcode Cloud's
# monotonic CI_BUILD_NUMBER into CURRENT_PROJECT_VERSION before generating.
# CFBundleVersion is driven from that build setting (see project.yml), so this
# flows through to the app and both extensions. Only touches project.yml when
# running under Xcode Cloud (CI_BUILD_NUMBER set) — local generates are unchanged.
if [ -n "${CI_BUILD_NUMBER:-}" ]; then
  echo "▸ stamping build number $CI_BUILD_NUMBER into project.yml"
  sed -i '' -E "s/^([[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*).*/\1\"$CI_BUILD_NUMBER\"/" project.yml
fi

xcodegen generate

echo "──────── ios/ after generate ────────"
ls -la

if [ ! -d "$REPO/ios/LChat.xcodeproj" ]; then
  echo "✗ ERROR: xcodegen ran but $REPO/ios/LChat.xcodeproj does not exist" >&2
  exit 1
fi
echo "──────── generated schemes ────────"
ls -la "$REPO/ios/LChat.xcodeproj/xcshareddata/xcschemes/" || true
echo "✓ project present: $REPO/ios/LChat.xcodeproj"
echo "════════════ ci_post_clone: done ════════════"
