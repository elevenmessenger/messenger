#!/usr/bin/env node
// lchat-dev-bot — mint an agent invite, provision the Claude bot, and run it,
// against a local lchat server (e.g. one started by tools/lchat-dev-up.mjs).
// One command instead of the mint + `bot provision` + `bot run` dance.
//
// Usage:
//   ANTHROPIC_API_KEY=sk-ant-... \
//     tools/lchat-dev-bot.mjs --base http://127.0.0.1:PORT --admin ADMINTOKEN
//
//   --base URL       the running server (required; from lchat-dev-up's output)
//   --admin TOKEN    the server's admin token (required; from lchat-dev-up)
//   --name NAME      bot name shown in the roster (default: Claude)
//   --session PATH   session file to keep the bot's identity in. If it exists,
//                    the bot is REUSED (no new invite); if omitted, a throwaway
//                    session is minted and deleted on exit.
//   --available/--no-available  show the bot in members' "Helpers" list (default: on)
//
// Uses web/static/crypto.js (the exact browser crypto) to mint the agent
// invite, builds the binary from this checkout, provisions, then runs.
// ANTHROPIC_API_KEY is required for the bot to actually build member apps.
// Ctrl-C stops the bot (and deletes the throwaway session).

import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { randomSecret, deriveInvite } from "../web/static/crypto.js";
import { readConfig } from "./dev-config.mjs";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function arg(name, def) {
  const i = process.argv.indexOf(`--${name}`);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : def;
}
function log(msg) {
  process.stderr.write(`lchat-dev-bot: ${msg}\n`);
}
function die(msg) {
  log(msg);
  process.exit(1);
}

if (process.argv.includes("-h") || process.argv.includes("--help")) {
  process.stdout.write(
    "lchat-dev-bot — mint an agent invite, provision + run the Claude bot\n" +
      "  ANTHROPIC_API_KEY=… tools/lchat-dev-bot.mjs [--base http://127.0.0.1:PORT] [--admin TOKEN]\n" +
      "  --base/--admin default to .lchat-dev.json (written by lchat-dev-up), then $LCHAT_BASE/$LCHAT_ADMIN_TOKEN\n" +
      "  --name NAME  --session PATH  --no-available\n",
  );
  process.exit(0);
}

// Fall back to whatever lchat-dev-up wrote so a bare `tools/lchat-dev-bot.mjs`
// just works against the running local server. Order: explicit flag > env >
// dev config file.
const cfg = readConfig() || {};
const base = (arg("base", process.env.LCHAT_BASE || cfg.base) || "").replace(/\/$/, "");
const admin = arg("admin", process.env.LCHAT_ADMIN_TOKEN || cfg.adminToken);
const name = arg("name", "Claude");
const available = !process.argv.includes("--no-available");
const apiKey = process.env.ANTHROPIC_API_KEY || "";

if (!base) die("set --base (or LCHAT_BASE, or run lchat-dev-up first) to the server URL, e.g. http://127.0.0.1:8080");
if (!admin) die("set --admin (or LCHAT_ADMIN_TOKEN, or run lchat-dev-up first) to the server's admin token");

async function reachable() {
  try {
    return (await fetch(`${base}/api/version`)).ok;
  } catch {
    return false;
  }
}

// Mint an agent invite via the admin API and return its secret T.
async function mintAgentInvite() {
  const T = randomSecret();
  const d = await deriveInvite(T);
  const res = await fetch(`${base}/api/admin/key-invites`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${admin}` },
    body: JSON.stringify({
      label: name,
      id: d.id,
      claim_hash: d.claimHash,
      agent: true,
      available_to_members: available,
      description: "General assistant",
    }),
  });
  if (!res.ok) throw new Error(`mint agent invite -> HTTP ${res.status} ${await res.text().catch(() => "")}`.trim());
  return T;
}

async function main() {
  if (!(await reachable())) die(`can't reach ${base}/api/version — is the server running?`);
  if (!apiKey) log("⚠️  ANTHROPIC_API_KEY is not set — the bot will connect but can't build apps.");

  // Build the binary from this checkout.
  const workDir = mkdtempSync(path.join(tmpdir(), "lchat-dev-bot-"));
  const binPath = path.join(workDir, "lchat");
  log("building lchat from this checkout...");
  execFileSync("go", ["build", "-o", binPath, "."], { cwd: REPO_ROOT, stdio: "inherit" });

  // Session: reuse an existing one, else mint+provision into a (throwaway) file.
  let session = arg("session");
  const throwaway = !session;
  if (throwaway) session = path.join(workDir, `${name}.session.json`);

  let cleaned = false;
  let bot;
  const cleanup = () => {
    if (cleaned) return;
    cleaned = true;
    bot?.kill();
    rmSync(workDir, { recursive: true, force: true });
    if (!throwaway) log(`(kept session ${session})`);
  };
  process.on("SIGINT", () => { cleanup(); process.exit(0); });
  process.on("SIGTERM", () => { cleanup(); process.exit(0); });
  process.on("exit", cleanup);

  if (existsSync(session)) {
    log(`reusing existing session ${session} (skipping invite + provision)`);
  } else {
    log("minting an agent invite...");
    const T = await mintAgentInvite();
    log(`provisioning "${name}"...`);
    execFileSync(binPath, ["bot", "provision", "-base", base, "-session", session, "-name", name], {
      stdio: "inherit",
      env: { ...process.env, LCHAT_INVITE: T },
    });
  }

  console.log("");
  console.log(`Bot:      ${name}`);
  console.log(`Server:   ${base}`);
  console.log(`Session:  ${session}${throwaway ? " (throwaway — deleted on Ctrl-C)" : ""}`);
  console.log(`AI build: ${apiKey ? "enabled" : "DISABLED (set ANTHROPIC_API_KEY)"}`);
  console.log("");
  console.log("👉 Open (or reload) your browser now so your client grants the instance");
  console.log("   key to this bot — required before it can build/deploy member apps.");
  console.log("   Then: ＋ New chat → Helpers → " + name + " → “build me a habit tracker”.");
  console.log("");
  console.log("Ctrl-C to stop.");
  console.log("");

  log("running the bot...");
  bot = spawn(binPath, ["bot", "run", "-base", base, session], {
    env: { ...process.env, ANTHROPIC_API_KEY: apiKey },
  });
  bot.stdout.pipe(process.stderr);
  bot.stderr.pipe(process.stderr);
  await new Promise((resolve) => bot.on("exit", resolve));
}

main().catch((e) => die(e.message));
