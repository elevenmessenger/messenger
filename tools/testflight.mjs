#!/usr/bin/env node
// 🤖 Manage TestFlight beta testers for the iOS app via the App Store
// Connect API — the encoded form of "add so-and-so to TestFlight", so the
// task never becomes a hand-run curl sequence (CLAUDE.md § Deploy: NO LLM
// COOKBOOKS). Companion to tools/ios-perf-pull.mjs, which owns the same
// auth shape (ASC API key JWT) for the perf-telemetry pull.
//
//   node tools/testflight.mjs groups
//   node tools/testflight.mjs list [--group NAME]
//   node tools/testflight.mjs add <email> [--group NAME] [--first X] [--last Y]
//
// `add` invites the email to a beta group (Apple sends the invite email).
// With one eligible group on the app the --group flag is optional; internal
// (Apple-team-member) groups are never picked implicitly. Adding an email
// that's already a tester is a no-op on Apple's side — safe to re-run.
//
// Auth is the existing ASC API key (key id ZKYQ9S394B, Admin — the same one
// TestFlight uploads and notarization use; the .p8 stays in the operator
// vault, never in the repo). Flags/env:
//   --key / LCHAT_ASC_KEY_FILE      path to the .p8 (required)
//   --key-id / LCHAT_ASC_KEY_ID     default ZKYQ9S394B
//   --issuer / LCHAT_ASC_ISSUER_ID  default 9ff11cd1-6ee9-4183-8832-839a0eb15c1a
//   --app / LCHAT_ASC_APP_ID        default 6787060127 (Eleven Messenger)
import { readFileSync } from "node:fs";
import { createPrivateKey, sign } from "node:crypto";
import { fileURLToPath } from "node:url";

const API = "https://api.appstoreconnect.apple.com";

// ---- args ------------------------------------------------------------------

const args = process.argv.slice(2);
function flag(name) {
  return args.indexOf(name) >= 0;
}
function opt(name, fallback) {
  const i = args.indexOf(name);
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback;
}

const keyFile = opt("--key", process.env.LCHAT_ASC_KEY_FILE);
const keyID = opt("--key-id", process.env.LCHAT_ASC_KEY_ID ?? "ZKYQ9S394B");
const issuer = opt("--issuer", process.env.LCHAT_ASC_ISSUER_ID ?? "9ff11cd1-6ee9-4183-8832-839a0eb15c1a");
const appID = opt("--app", process.env.LCHAT_ASC_APP_ID ?? "6787060127");
const groupName = opt("--group", null);

// Positionals = args minus flags and their values (every flag here takes one).
const positionals = [];
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith("--")) {
    if (args[i] !== "--help") i++; // skip the flag's value
    continue;
  }
  positionals.push(args[i]);
}
const verb = positionals[0];

function usage(code) {
  // The header comment IS the usage — print it rather than maintaining a copy.
  const self = readFileSync(fileURLToPath(import.meta.url), "utf8");
  const header = [];
  for (const line of self.split("\n").slice(1)) {
    if (!line.startsWith("//")) break; // the header ends at the first import
    header.push(line.replace(/^\/\/ ?/, ""));
  }
  console.error(header.join("\n"));
  process.exit(code);
}

if (flag("--help") || !verb || !["groups", "list", "add"].includes(verb)) usage(flag("--help") ? 0 : 2);
if (!keyFile) {
  console.error("Missing the ASC API key: --key <path to .p8> (or LCHAT_ASC_KEY_FILE).");
  process.exit(2);
}

// ---- ASC JWT (ES256, no dependencies) --------------------------------------
// Same shape as ios-perf-pull.mjs: ES256, aud=appstoreconnect-v1, raw r||s
// signature via dsaEncoding "ieee-p1363".

const b64url = (buf) => Buffer.from(buf).toString("base64url");

function mintJWT() {
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: "ES256", kid: keyID, typ: "JWT" }));
  const payload = b64url(JSON.stringify({ iss: issuer, iat: now, exp: now + 600, aud: "appstoreconnect-v1" }));
  const key = createPrivateKey(readFileSync(keyFile, "utf8"));
  const sig = sign("sha256", Buffer.from(`${header}.${payload}`), { key, dsaEncoding: "ieee-p1363" });
  return `${header}.${payload}.${b64url(sig)}`;
}

const jwt = mintJWT();

async function api(method, path, body) {
  const res = await fetch(`${API}${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${jwt}`,
      Accept: "application/json",
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  const json = text ? JSON.parse(text) : null;
  if (!res.ok) {
    const detail = json?.errors?.map((e) => `${e.title}: ${e.detail}`).join("; ") ?? text.slice(0, 400);
    throw new Error(`${method} ${path} → ${res.status}: ${detail}`);
  }
  return json;
}

// ---- groups ----------------------------------------------------------------

async function fetchGroups() {
  const resp = await api("GET", `/v1/betaGroups?filter[app]=${appID}&limit=50`);
  return (resp?.data ?? []).map((g) => ({
    id: g.id,
    name: g.attributes?.name,
    internal: !!g.attributes?.isInternalGroup,
  }));
}

function pickGroup(groups) {
  if (groupName) {
    const g = groups.find((x) => x.name === groupName);
    if (!g) {
      console.error(`No beta group named "${groupName}". Groups: ${groups.map((x) => x.name).join(", ") || "(none)"}`);
      process.exit(2);
    }
    return g;
  }
  // Internal groups hold Apple-team members, not invitees — never implicit.
  const external = groups.filter((g) => !g.internal);
  if (external.length === 1) return external[0];
  console.error(
    external.length === 0
      ? "No external beta group exists — create one in App Store Connect first."
      : `Multiple external groups — pick one with --group: ${external.map((x) => x.name).join(", ")}`
  );
  process.exit(2);
}

// ---- verbs -----------------------------------------------------------------

if (verb === "groups") {
  const groups = await fetchGroups();
  for (const g of groups) console.log(`${g.name}${g.internal ? "  (internal)" : ""}`);
  const n = groups.length;
  console.error(`${n.toLocaleString("en")} ${n === 1 ? "group" : "groups"}`);
}

if (verb === "list") {
  const groups = await fetchGroups();
  const g = pickGroup(groups);
  const resp = await api("GET", `/v1/betaTesters?filter[betaGroups]=${g.id}&limit=200`);
  const testers = resp?.data ?? [];
  for (const t of testers) {
    const a = t.attributes ?? {};
    const name = [a.firstName, a.lastName].filter(Boolean).join(" ");
    console.log(`${a.email}${name ? `  (${name})` : ""}  [${a.state ?? "?"}]`);
  }
  const n = testers.length;
  console.error(`${n.toLocaleString("en")} ${n === 1 ? "tester" : "testers"} in "${g.name}"`);
}

if (verb === "add") {
  const email = positionals[1];
  if (!email || !email.includes("@")) {
    console.error("add needs an email: node tools/testflight.mjs add <email>");
    process.exit(2);
  }
  const groups = await fetchGroups();
  const g = pickGroup(groups);
  if (g.internal) {
    console.error(`"${g.name}" is an internal group — its testers are Apple team members, not invitees.`);
    process.exit(2);
  }
  const attributes = { email };
  const first = opt("--first", null);
  const last = opt("--last", null);
  if (first) attributes.firstName = first;
  if (last) attributes.lastName = last;
  await api("POST", "/v1/betaTesters", {
    data: {
      type: "betaTesters",
      attributes,
      relationships: { betaGroups: { data: [{ type: "betaGroups", id: g.id }] } },
    },
  });
  console.log(`Invited ${email} to "${g.name}" — Apple emails the TestFlight invite.`);
}
