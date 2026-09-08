#!/bin/bash
# Shared native core: one pinned toolchain and binding generator for both hosts.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export GOTOOLCHAIN=go1.26.0
binding_version=v0.0.0-20260821190718-4776eadac327
export GOBIN="$root/mobile/build/bin"
mkdir -p "$GOBIN"
export PATH="$GOBIN:$PATH"
# Install into this worktree, so another project's gomobile cannot silently
# change the generated ABI. Go's build cache makes unchanged installs cheap.
go install "golang.org/x/mobile/cmd/gomobile@$binding_version"
go install "golang.org/x/mobile/cmd/gobind@$binding_version"
cd "$root/mobile"
case "${1:-}" in
 apple)
  mkdir -p "$root/mobile/build/apple" "$root/ios/LChatCore/Frameworks/MobileCore.xcframework"
  gomobile bind -target=ios,iossimulator,macos -o "$root/mobile/build/apple/MobileCore.xcframework" .
  # Generate away from the Swift package: binding generation removes its output
  # first, which otherwise makes Xcode's package discovery see a missing target.
  rsync -a --delete "$root/mobile/build/apple/MobileCore.xcframework/" "$root/ios/LChatCore/Frameworks/MobileCore.xcframework/" ;;

 android)
  if [[ -n "${JAVA_HOME:-}" ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
  export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
  export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/28.2.13676358"
  mkdir -p "$root/android/app/libs"
  gomobile bind -target=android -androidapi=26 -o "$root/mobile/build/mobilecore.aar" .
  mv "$root/mobile/build/mobilecore.aar" "$root/android/app/libs/mobilecore.aar" ;;
 *) echo 'usage: tools/dev build core-apple|core-android' >&2; exit 2 ;;
esac
