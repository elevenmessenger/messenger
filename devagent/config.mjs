// Dev-agent config — all operator-owned, all from env. NONE of this lives on the
// lchat server (see docs/dev-agent.md): the model key, the GitHub token, and the
// Miren creds are the dev agent's own, exactly like the chat sidecar's
// ANTHROPIC_API_KEY. A server compromise must never yield push/deploy power.
import { fileURLToPath } from "node:url";

export const BASE = (process.env.LCHAT_BASE || "").replace(/\/$/, "");
export const WS_BASE = BASE.replace(/^http/, "ws"); // https->wss, http->ws
export const NAME = process.env.DEVAGENT_NAME || "Dev";
export const MODEL = process.env.DEVAGENT_MODEL || "claude-opus-4-8";
// Cheap model for the intake step (is this chat, or a real build request?).
export const TRIAGE_MODEL = process.env.DEVAGENT_TRIAGE_MODEL || "claude-haiku-4-5";

// The git checkout the agent works in, and a scratch dir for per-request
// worktrees. Default REPO_DIR is the repo root (this file lives in <repo>/devagent),
// so `npm start` from a normal checkout "just works" locally. Hosted deploys set
// DEVAGENT_REPO to a disk-backed clone (see the Dockerfile entrypoint).
export const REPO_DIR = process.env.DEVAGENT_REPO || fileURLToPath(new URL("..", import.meta.url));
export const WORKSPACE_DIR = process.env.DEVAGENT_WORKSPACE || "/tmp/devagent-work";
export const BASE_BRANCH = process.env.DEVAGENT_BASE_BRANCH || "main";

// Identity/session (device token + ECDH private key) — the dev agent's own,
// persisted next to this module locally, or on the /data disk when hosted.
export const SESSION_PATH =
  process.env.LCHAT_SESSION || fileURLToPath(new URL("./session.json", import.meta.url));

// Optional: pin to a single control thread id. Unset = respond in any thread the
// bot has been added to (you control membership, so that's already scoped).
export const PIN_THREAD = process.env.DEVAGENT_THREAD || "";

// Deploy: OFF by default. When on, "deploy to test" redeploys the LAST branch the
// bot built to the throwaway instance ONLY. app/host/cluster are OUR constants —
// never the model's choice (see docs/dev-agent.md § Deploy).
export const ALLOW_DEPLOY = process.env.DEVAGENT_ALLOW_DEPLOY === "1";
export const TEST_APP = process.env.DEVAGENT_TEST_APP || "test";
export const TEST_HOST = process.env.DEVAGENT_TEST_HOST || "test.luan.chat";
export const CLUSTER = process.env.MIREN_CLUSTER || "luanchat";
// If unset, the token is recovered at deploy time via `miren env get` so the
// redeploy REUSES the instance's token (minting a new one breaks its admin link).
export const TEST_ADMIN_TOKEN = process.env.DEVAGENT_TEST_ADMIN_TOKEN || "";

// The tool boundary for the coding run. THIS is the security boundary
// (docs/dev-agent.md): scoped Bash prefix rules mean the agent can build, test,
// commit, and open PRs — and literally nothing else. Extend deliberately.
// The agent edits + verifies only. It does NOT touch git or gh — the orchestrator
// commits whatever the agent leaves and opens the PR (see runner.mjs). That's more
// reliable (the model can't stop before pushing) and a tighter boundary.
export const ALLOWED_TOOLS = [
  "Read", "Edit", "Write", "Glob", "Grep",
  "Bash(go test *)", "Bash(go build *)", "Bash(go vet *)", "Bash(gofmt *)",
  "Bash(node --check *)", "Bash(npm test *)", "Bash(npm run *)",
];
export const DISALLOWED_TOOLS = [
  "Bash(git *)", "Bash(gh *)", "Bash(rm *)", "Bash(curl *)", "Bash(wget *)",
  "Bash(miren *)", "Bash(sudo *)", "WebFetch", "WebSearch",
];

// Max image attachments forwarded to the model from one message.
export const IMAGE_MAX = Number(process.env.DEVAGENT_IMAGE_MAX || 8);

// How many recent messages to include as conversation context, so follow-ups
// like "try again" / "also do X" / "the other one" resolve against history.
export const HISTORY = Number(process.env.DEVAGENT_HISTORY || 14);

// Max requests that can be stacked per thread while one is running.
export const QUEUE_MAX = Number(process.env.DEVAGENT_QUEUE_MAX || 10);

// Kept under the server's 15-min message-edit window so the live status line can
// always be edited into the final result (see makeStatus in devbot.mjs).
export const RUN_TIMEOUT_MS = Number(process.env.DEVAGENT_TIMEOUT_MS || 12 * 60 * 1000);
export const MAX_TURNS = Number(process.env.DEVAGENT_MAX_TURNS || 80);

export function requireBase() {
  if (!BASE) {
    console.error("Set LCHAT_BASE to your instance URL, e.g. https://test.luan.chat");
    process.exit(1);
  }
}
