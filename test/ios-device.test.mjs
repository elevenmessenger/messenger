// 🤖 `./tools/dev install ios`: finding the phone, and signing with the key in
// the keychain (tools/ios-device.mjs). No phone, key or Apple account is used.
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync, statSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { ASC_SERVICE, ascAuth, firstPairediPhone, installBuildArgs } from "../tools/ios-device.mjs";

const HEAD = "Name            Hostname   Identifier                                    State                Model                        Reality\n";
const SIM = "iPhone 18 Pro              B9E1B30F-B3F8-44B1-8642-DBAA5025A1E0 (UDID)   connected            iPhone 18 Pro (iPhone19,2)   simulated\n";
const PEM = "-----BEGIN PRIVATE KEY-----\nbm90IGEga2V5\n-----END PRIVATE KEY-----";

test("finds a phone listed by UDID or by UUID, never a simulator", () => {
  const udid = "Someone’s iPhone           00008160-00AABBCCDDEE0011 (UDID)              available (paired)   iPhone 18 Pro (iPhone19,2)   physical\n";
  const uuid = "Someone’s iPhone   x.local   0A1B2C3D-1111-2222-3333-444455556666   connected   iPhone 16 Pro (iPhone17,1)   physical\n";
  assert.equal(firstPairediPhone(HEAD + SIM + udid), "00008160-00AABBCCDDEE0011");
  assert.equal(firstPairediPhone(HEAD + SIM + uuid), "0A1B2C3D-1111-2222-3333-444455556666");
  assert.equal(firstPairediPhone(HEAD + SIM), null);
  assert.equal(firstPairediPhone(udid.replace("available (paired)", "unavailable")), null);
});

const keychain = (over = {}) => (args) => {
  assert.equal(args[2], ASC_SERVICE);
  if (args.includes("-w")) return Buffer.from(over.pem ?? PEM).toString("base64") + "\n";
  return `keychain: "login"\nattributes:\n    "acct"<blob>="KEY123"\n    "icmt"<blob>="${over.issuer ?? "issuer-1"}"\n`;
};

test("the keychain's key becomes a private temp file, gone after cleanup", () => {
  const a = ascAuth({ env: {}, security: keychain() });
  assert.equal(a.from, "keychain");
  assert.deepEqual([a.flags[0], a.flags[2], a.flags[3], a.flags[4], a.flags[5]],
    ["-authenticationKeyPath", "-authenticationKeyID", "KEY123", "-authenticationKeyIssuerID", "issuer-1"]);
  const file = a.flags[1];
  assert.equal(readFileSync(file, "utf8"), PEM + "\n");
  assert.equal(statSync(file).mode & 0o777, 0o600);
  a.cleanup();
  assert.equal(existsSync(file), false);
});

test("the environment wins, no key means none, half a key is an error", () => {
  const env = { LCHAT_ASC_KEY_PATH: "/k.p8", LCHAT_ASC_KEY_ID: "A", LCHAT_ASC_ISSUER_ID: "B" };
  assert.deepEqual(ascAuth({ env, security: () => assert.fail("read the keychain") }).flags,
    ["-authenticationKeyPath", "/k.p8", "-authenticationKeyID", "A", "-authenticationKeyIssuerID", "B"]);
  assert.deepEqual(ascAuth({ env: {}, security: () => null }).flags, []);
  assert.throws(() => ascAuth({ env: {}, security: keychain({ issuer: "" }) }), /store-asc-key/);
  assert.throws(() => ascAuth({ env: {}, security: keychain({ pem: "nope" }) }), /store-asc-key/);
});

test("builds for that phone, and registers it only when asked", () => {
  const base = { project: "p", derived: "d", device: "ID1", auth: ["-authenticationKeyPath", "k"] };
  const plain = installBuildArgs(base);
  assert.ok(plain.includes("id=ID1") && plain.includes("-authenticationKeyPath"));
  assert.ok(!plain.includes("-allowProvisioningDeviceRegistration"));
  assert.ok(installBuildArgs({ ...base, register: true }).includes("-allowProvisioningDeviceRegistration"));
});

test("a mistyped flag stops before anything is built", () => {
  const r = spawnSync("node", ["tools/dev", "install", "ios", "--regster"], { encoding: "utf8", timeout: 20000, env: { ...process.env, PATH: "/nonexistent:" + process.execPath.replace(/\/node$/, "") } });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /Unknown flag --regster/);
});
