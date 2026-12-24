// 🤖 `./tools/dev testbuild mac|ios`: both apps in Release, called "Eleven Test"
// with the green icon, for someone to try before a release exists. Nothing is
// installed, uploaded or published. Split out of tools/dev so what goes into a
// build can be tested without making one (test/test-build.test.mjs).
import path from "node:path";

export const TEST_NAME = "Eleven Test";
export const APPS = { mac: `${TEST_NAME}.app`, ios: "LChat.app" };
// The website and the join page only hand a sign-in back to an
// elevenmessenger.alt-… scheme (home/web/static/restore-payload.js).
export const MAC_SUFFIX = ".alt-testbuild";

// The version is the released one's with ".1" on the build: the update check
// has nothing newer to offer, and it can't be taken for a release.
export function testBuildArgs(which, { ios, derived, version, build, auth = [] }) {
  const args = [
    "-jobs", "4",
    "-project", path.join(ios, "LChat.xcodeproj"),
    "-configuration", "Release",
    "-derivedDataPath", derived,
    "-allowProvisioningUpdates", ...auth,
    "CODE_SIGN_STYLE=Automatic",
    `MARKETING_VERSION=${version}`, `CURRENT_PROJECT_VERSION=${build}.1`,
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=TESTBUILD",
  ];
  if (which === "mac") {
    // Its own bundle id and its own empty keychain: beside the real app, blind to it.
    args.push("-scheme", "LChatMac", "-destination", "generic/platform=macOS",
      `CODE_SIGN_ENTITLEMENTS=${path.join(ios, "LChatMac", "LChatMac-Test.entitlements")}`,
      `LCHAT_MAC_ALT_SUFFIX=${MAC_SUFFIX}`, `LCHAT_MAC_DISPLAY_NAME=${TEST_NAME}`,
      "LCHAT_MAC_APPICON=AppIconDevLive", "LCHAT_MAC_SPARKLE_AUTOCHECK=NO");
  } else {
    // The real bundle id, because saved keys, push and invite links only work
    // with that one. So it REPLACES the released app on the phone.
    args.push("-scheme", "LChat", "-destination", "generic/platform=iOS",
      `LCHAT_IOS_DISPLAY_NAME=${TEST_NAME}`, "ASSETCATALOG_COMPILER_APPICON_NAME=AppIconDevLive");
  }
  return [...args, "build"];
}

// Why a Mac build must not be opened, or null. Read from what was signed, not
// from what was asked for.
export function notIsolated(entitlements) {
  if (entitlements.includes("messenger.shared")) return "it can read the real app's keychain";
  if (entitlements.includes("group.com.elevenmessenger")) return "it can read the real app's messages";
  if (!entitlements.includes("com.apple.security.app-sandbox")) return "it isn't sandboxed";
  if (!entitlements.includes(`messenger.mac${MAC_SUFFIX}`)) return "it has no keychain of its own, so it can't stay signed in";
  return null;
}
