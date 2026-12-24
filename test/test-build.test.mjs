// 🤖 What a test build is made of (tools/test-build.mjs). Nothing is built.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { MAC_SUFFIX, notIsolated, testBuildArgs } from "../tools/test-build.mjs";
import { validReturnScheme } from "../home/web/static/restore-payload.js";

const base = { ios: "/r/ios", derived: "/r/ios/build-test", version: "0.9.18", build: "32" };

test("both are Release, four at a time, and named as tests", () => {
  for (const which of ["mac", "ios"]) {
    const a = testBuildArgs(which, base);
    assert.equal(a[a.indexOf("-configuration") + 1], "Release");
    assert.equal(a[a.indexOf("-jobs") + 1], "4");
    assert.ok(a.some((x) => x.endsWith("_DISPLAY_NAME=Eleven Test")) && a.some((x) => x.endsWith("=AppIconDevLive")));
    assert.ok(a.includes("CURRENT_PROJECT_VERSION=32.1") && !a.includes("archive"));
  }
});

test("the iPhone's keeps the real bundle id, the Mac's never does", () => {
  assert.ok(!testBuildArgs("ios", base).some((x) => x.includes("BUNDLE_ID")));
  assert.ok(testBuildArgs("mac", base).includes(`LCHAT_MAC_ALT_SUFFIX=${MAC_SUFFIX}`));
});

test("the Mac's entitlements keep it out of the real account", () => {
  const xml = readFileSync("ios/LChatMac/LChatMac-Test.entitlements", "utf8").replace(/<!--[\s\S]*?-->/g, "");
  const signed = xml.replace("$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)", "J5NDF5PCD8.com.elevenmessenger.messenger.mac" + MAC_SUFFIX);
  assert.equal(notIsolated(signed), null);
  const real = readFileSync("ios/LChatMac/LChatMac.entitlements", "utf8");
  assert.match(notIsolated(real), /keychain/);
  assert.match(notIsolated(signed.replace(/messenger\.mac\.alt-testbuild/, "x")), /stay signed in/);
});

test("a sign-in finished in the browser may come back to it", () => {
  assert.ok(validReturnScheme("elevenmessenger" + MAC_SUFFIX));
});

test("a mistyped app stops before anything is built", () => {
  const r = spawnSync("node", ["tools/dev", "testbuild", "iphone"], { encoding: "utf8", timeout: 20000 });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /testbuild mac\|ios/);
});
