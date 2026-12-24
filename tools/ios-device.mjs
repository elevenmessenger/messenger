// 🤖 What `./tools/dev install ios` needs beyond xcodebuild: which iPhone, and
// how to sign for it. Split out of tools/dev so it can be tested without a
// phone or a key (test/ios-device.test.mjs).
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

// The keychain item `./deploy/ops native store-asc-key` writes: the .p8 PEM in
// base64, the key id as its account, the issuer id as its comment.
export const ASC_SERVICE = process.env.LCHAT_ASC_KEYCHAIN_SERVICE || "eleven-asc-api-key";

// The first physical iPhone in `xcrun devicectl list devices`. Its id comes in
// two shapes: a CoreDevice UUID (8-4-4-4-12) or, from newer Xcodes, the
// phone's own UDID (8-16).
export function firstPairediPhone(list) {
  for (const line of list.split("\n")) {
    if (!/\b(available|connected)\b/i.test(line)) continue;
    if (!/physical/i.test(line) || /simulated/i.test(line)) continue;
    const id = line.match(/\b([A-F0-9]{8}-(?:[A-F0-9]{4}-){3}[A-F0-9]{12}|[A-F0-9]{8}-[A-F0-9]{16})\b/i);
    if (id) return id[1];
  }
  return null;
}

// The App Store Connect key, as xcodebuild's -authenticationKey* flags: from
// LCHAT_ASC_KEY_PATH/_KEY_ID/_ISSUER_ID if set, else from the login keychain,
// else none (xcodebuild then needs the team's account signed in to Xcode).
// xcodebuild only takes a key FILE, so the keychain's copy is written to a
// private temp folder; call cleanup() when the build is done.
export function ascAuth({ env = process.env, security = runSecurity } = {}) {
  const none = { flags: [], from: null, cleanup() {} };
  const { LCHAT_ASC_KEY_PATH: file, LCHAT_ASC_KEY_ID: id, LCHAT_ASC_ISSUER_ID: issuer } = env;
  if (file && id && issuer) return { flags: flags(file, id, issuer), from: "environment", cleanup() {} };
  const item = security(["find-generic-password", "-s", ASC_SERVICE]);
  if (item === null) return none;
  const attr = (name) => item.match(new RegExp(`^ *"${name}"<blob>="(.*)"$`, "m"))?.[1];
  const pem = Buffer.from((security(["find-generic-password", "-s", ASC_SERVICE, "-w"]) || "").trim(), "base64").toString("utf8");
  if (!attr("acct") || !attr("icmt") || !pem.includes("BEGIN PRIVATE KEY")) {
    throw new Error(`the keychain's ${ASC_SERVICE} item is incomplete: run ./deploy/ops native store-asc-key again`);
  }
  const dir = mkdtempSync(path.join(tmpdir(), "lchat-asc-")); // mkdtemp makes it 0700
  const p8 = path.join(dir, "asc.p8");
  writeFileSync(p8, pem.endsWith("\n") ? pem : pem + "\n", { mode: 0o600 });
  return {
    flags: flags(p8, attr("acct"), attr("icmt")),
    from: "keychain",
    cleanup() { rmSync(dir, { recursive: true, force: true }); },
  };
}

function flags(file, id, issuer) {
  return ["-authenticationKeyPath", file, "-authenticationKeyID", id, "-authenticationKeyIssuerID", issuer];
}

// null when there is no such item (or no `security`: not a Mac).
function runSecurity(args) {
  try {
    return execFileSync("security", args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    return null;
  }
}

// The xcodebuild arguments for one phone. The destination is the phone itself,
// not "any iPhone": that is what makes Xcode refresh a signing profile the
// phone isn't in, and say so now rather than when the phone refuses the app.
// Registering a phone with the Apple team uses one of its yearly places, so it
// only ever happens when asked for by name (--register).
export function installBuildArgs({ project, derived, device, auth = [], register = false }) {
  return [
    "-jobs", "4",
    "-project", project,
    "-scheme", "LChat",
    "-destination", `id=${device}`,
    "-derivedDataPath", derived,
    "-allowProvisioningUpdates",
    ...(register ? ["-allowProvisioningDeviceRegistration"] : []),
    ...auth,
    "CODE_SIGN_STYLE=Automatic",
    "build",
  ];
}
