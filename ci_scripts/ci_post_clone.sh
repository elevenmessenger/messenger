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

echo "▸ ci_post_clone: generating the Xcode project with XcodeGen"

# Don't let brew spend minutes auto-updating itself/formulae on every build.
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "▸ installing xcodegen via Homebrew"
  brew install xcodegen
fi

xcodegen --version

# project.yml lives in ios/. Generate in place so ios/LChat.xcodeproj (and its
# shared schemes) exist for the build.
cd "$CI_PRIMARY_REPOSITORY_PATH/ios"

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

echo "▸ ci_post_clone: done — $(ls -d LChat.xcodeproj)"
