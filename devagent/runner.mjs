// The orchestrator: turn a plain-English instruction into a PR (runFeature), and
// redeploy a built branch to the throwaway instance (deployToTest). The coding
// itself runs in the Claude Agent SDK's loop inside a fresh git worktree; the
// tool boundary in config.mjs is what keeps it to "build + PR, nothing else".
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { query } from "@anthropic-ai/claude-agent-sdk";
import { sh, git } from "./git.mjs";
import * as cfg from "./config.mjs";

const log = (m) => {
  try {
    fs.writeSync(1, `${m}\n`);
  } catch {}
};

let seq = 0;
const nextId = () => `${Date.now().toString(36)}-${(seq++).toString(36)}`;
const slugify = (s) =>
  (s || "change").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 40) || "change";

// What the agent is told on top of the repo's own CLAUDE.md. The agent EDITS and
// VERIFIES; the harness owns git/commit/push/PR (so the model can't stop before
// pushing, and edits are committed before the worktree is torn down).
const APPEND_SYSTEM = `
You are ${cfg.NAME}, an autonomous coding agent working in a checkout of this repository.
You are ALREADY on a fresh feature branch checked out in your working directory — just start.
Read CLAUDE.md and follow the repo's own conventions. Make ONLY the requested change; no extra refactoring.

When the change is complete:
  1. Run the relevant checks — e.g. \`go test ./...\`, and \`node --check\` on any edited .js.
  2. If the change is user-visible, add a changelog entry (see CLAUDE.md).
  3. End with a short summary of what you changed and why.

You have NO browser, display, Playwright, or jsdom — you cannot run the app or reproduce UI,
visual, or rendering behavior interactively. For UI/CSS/layout/rendering bugs, diagnose from the
code and make your best-reasoned fix; do NOT spend your time budget trying to reproduce
empirically. You also have no git access — work from the current tree, don't try to inspect history.

Do NOT run git or gh, and do NOT commit, push, or open a PR — the harness commits whatever
you leave in the working tree, pushes the branch, and opens the PR for you. Just leave the
finished edit in place. If you CANNOT complete it cleanly, undo your edits so the working tree
is unchanged and explain the problem — then the harness will report that nothing was opened.
Never touch the ${cfg.BASE_BRANCH} branch directly.
`.trim();

// Intake: decide whether a message is a real code request (worth spinning up the
// coding agent + a worktree) or just chat/a question — and if it's chat, answer
// it here cheaply. One fast Haiku turn, no tools, no repo context.
const TRIAGE_SYSTEM = `
You are the intake for ${cfg.NAME}, an autonomous coding agent for a chat app's codebase.
A member just messaged you. Decide:
- If it's a request to CHANGE CODE (build a feature, fix a bug, tweak the UI, refactor, etc.),
  reply with EXACTLY the single word: BUILD  (nothing else).
- Otherwise (a greeting, small talk, or a question about what you can do), reply directly in
  1-3 short, friendly sentences. You may say that you turn feature requests into GitHub PRs and
  can deploy to the test instance when asked. Do NOT start coding, and do NOT say BUILD.
`.trim();

export async function triage(instruction, transcript = []) {
  const convo = transcript.length
    ? `Recent conversation in this chat (oldest first):\n${transcript.join("\n")}\n\n`
    : "";
  const prompt =
    `${convo}The user's latest message: "${instruction}"\n\n` +
    `Using the conversation for context — "try again", "also do X", "the other one", etc. refer to earlier messages — classify the latest message.`;
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), 60 * 1000);
  let out = "";
  try {
    for await (const msg of query({
      prompt,
      options: {
        cwd: os.tmpdir(), // neutral dir — no repo/CLAUDE.md context for triage
        model: cfg.TRIAGE_MODEL,
        systemPrompt: TRIAGE_SYSTEM, // replace the default coding-assistant prompt
        allowedTools: [],
        maxTurns: 1,
        abortController: ac,
      },
    })) {
      if (msg.type === "result") out = (msg.result || "").trim();
    }
  } finally {
    clearTimeout(timer);
  }
  const build = /^BUILD\b/i.test(out);
  return { build, reply: build ? "" : out };
}

// Build the agent's prompt. With images we use the streaming-input form (an
// async iterable yielding one user message with text + image blocks) so the
// coding agent can see screenshots the member posted; plain text stays a string.
function promptFor(instruction, images) {
  if (!images || !images.length) return instruction;
  const text = instruction || "Look at the attached screenshot(s) and make the change they indicate.";
  return (async function* () {
    yield {
      type: "user",
      parent_tool_use_id: null,
      message: {
        role: "user",
        content: [
          { type: "text", text },
          ...images.map((im) => ({
            type: "image",
            source: { type: "base64", media_type: im.mediaType, data: im.data },
          })),
        ],
      },
    };
  })();
}

// runFeature: fresh worktree -> agent run -> { ok, branch, url, summary }.
// The branch is left in place (its worktree is removed); deployToTest re-checks
// it out on demand. `images` (optional) are shown to the agent as vision input.
export async function runFeature(instruction, { onProgress = () => {}, images = [], transcript = [] } = {}) {
  const id = nextId();
  const branch = `devagent/${slugify(instruction)}-${id}`;
  const workdir = path.join(cfg.WORKSPACE_DIR, `req-${id}`);
  fs.mkdirSync(cfg.WORKSPACE_DIR, { recursive: true });

  // Fold recent chat history into the task so references ("try again", "also…",
  // "the other one") resolve. The branch/title still use the raw instruction.
  const task = transcript.length
    ? `Recent conversation in the chat that requested this (oldest first):\n${transcript.join("\n")}\n\n` +
      `Your task is the latest request above${instruction ? ` — in the user's words: "${instruction}"` : ""}. ` +
      `Use the conversation for context; ignore earlier acknowledgements and status updates from ${cfg.NAME}.`
    : instruction;

  // Always branch from the tip of origin/<base>, never from local uncommitted work.
  await git(cfg.REPO_DIR, ["fetch", "origin", cfg.BASE_BRANCH]);
  await git(cfg.REPO_DIR, ["worktree", "add", "-b", branch, workdir, `origin/${cfg.BASE_BRANCH}`]);

  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), cfg.RUN_TIMEOUT_MS);
  let resultText = "";
  let agentOk = false;
  let failure = null; // "timeout" (hit RUN_TIMEOUT) | "error" (agent run threw)
  try {
    for await (const msg of query({
      prompt: promptFor(task, images),
      options: {
        cwd: workdir,
        model: cfg.MODEL,
        permissionMode: "acceptEdits", // auto-apply edits; bash still gated by allowedTools
        allowedTools: cfg.ALLOWED_TOOLS,
        disallowedTools: cfg.DISALLOWED_TOOLS,
        appendSystemPrompt: APPEND_SYSTEM,
        maxTurns: cfg.MAX_TURNS,
        abortController: ac,
        stderr: (d) => log(`[sdk] ${String(d).trimEnd()}`),
      },
    })) {
      if (msg.type === "assistant") {
        const text = (msg.message?.content || [])
          .filter((b) => b.type === "text")
          .map((b) => b.text)
          .join("")
          .trim();
        if (text) onProgress(text);
      } else if (msg.type === "result") {
        resultText = msg.result || "";
        agentOk = msg.subtype === "success" && !msg.is_error;
      }
    }
  } catch (e) {
    // The timeout fires ac.abort(), which surfaces here as a throw — turn it into
    // a clean outcome rather than a scary "aborted by user" error.
    failure = ac.signal.aborted ? "timeout" : "error";
    if (failure === "error") log(`agent run error: ${e?.message || e}`);
  } finally {
    clearTimeout(timer);
  }

  const summary = (resultText || "").trim().slice(0, 1400);
  // Always tear the worktree down on the way out (after committing, so edits survive).
  const done = async (out) => {
    try {
      await git(cfg.REPO_DIR, ["worktree", "remove", "--force", workdir]);
    } catch (e) {
      log(`worktree remove: ${e.message}`);
    }
    return { branch, url: null, summary, ...out };
  };

  // Timed out or errored — clean up the worktree and report, no PR.
  if (failure) return done({ ok: false, reason: failure, summary });

  // The harness — not the model — owns commit/push/PR. Stage whatever the agent
  // left; if it changed nothing, there's nothing to open.
  await git(workdir, ["add", "-A"]);
  const staged = (await git(workdir, ["status", "--porcelain"])).stdout.trim();
  if (!staged) return done({ ok: false, reason: "no-changes" });

  // Light build gate: syntax-check changed JS, compile if Go changed. Catches the
  // obvious breakages before a PR; logic correctness is left to human review.
  const changed = staged.split("\n").map((l) => l.slice(3).trim()).filter(Boolean);
  try {
    for (const f of changed) {
      if (f.endsWith(".js") || f.endsWith(".mjs")) await sh("node", ["--check", f], { cwd: workdir });
    }
    if (changed.some((f) => f.endsWith(".go"))) {
      await sh("go", ["build", "./..."], { cwd: workdir, timeoutMs: 5 * 60 * 1000 });
    }
  } catch (e) {
    return done({ ok: false, reason: "verify-failed", summary: `${summary}\n\n(build check failed: ${e.message})` });
  }

  // Commit → push → open the PR.
  const rawTitle = (instruction || "").replace(/\s+/g, " ").trim() || "dev-agent change";
  const title = rawTitle.length > 72 ? rawTitle.slice(0, 69).replace(/\s+\S*$/, "") + "…" : rawTitle;
  const trailer = "Co-Authored-By: Claude <noreply@anthropic.com>";
  try {
    await git(workdir, ["commit", "-m", title, "-m", `${summary}\n\n${trailer}`]);
    await git(workdir, ["push", "-u", "origin", branch]);
    const pr = await sh(
      "gh",
      ["pr", "create", "--base", cfg.BASE_BRANCH, "--head", branch, "--title", title,
       "--body", `${summary}\n\n---\n🤖 Opened by the dev agent from a chat request.\n\n${trailer}`],
      { cwd: workdir }
    );
    const url = (pr.stdout.match(/https:\/\/github\.com\/[^\s]+\/pull\/\d+/) || [])[0] || pr.stdout.trim() || null;
    return done({ ok: !!url, reason: url ? "ok" : "no-url", url });
  } catch (e) {
    return done({ ok: false, reason: "git-failed", summary: `${summary}\n\n(couldn't open the PR: ${e.message})` });
  }
}

// deployToTest: redeploy a branch to the throwaway instance ONLY, serialized so
// two deploys can't strand the single instance's disk lease (docs/bots.md gotcha).
let deployLock = Promise.resolve();
export function deployToTest(branch, { onProgress = () => {} } = {}) {
  const run = async () => {
    if (!cfg.ALLOW_DEPLOY) throw new Error("deploy is disabled (set DEVAGENT_ALLOW_DEPLOY=1)");

    // Reuse the instance's existing admin token — minting a new one invalidates
    // its saved admin link (CLAUDE.local.md).
    let token = cfg.TEST_ADMIN_TOKEN;
    if (!token) {
      token = (
        await sh("miren", ["env", "get", "LCHAT_ADMIN_TOKEN", "-u", "-a", cfg.TEST_APP, "-C", cfg.CLUSTER])
      ).stdout.trim();
    }
    if (!token) throw new Error("no admin token (set DEVAGENT_TEST_ADMIN_TOKEN or authenticate miren)");

    const dir = path.join(cfg.WORKSPACE_DIR, `deploy-${branch.replace(/[^a-z0-9]+/gi, "-")}`);
    await git(cfg.REPO_DIR, ["fetch", "origin", branch]).catch(() => {});
    await git(cfg.REPO_DIR, ["worktree", "remove", "--force", dir]).catch(() => {});
    await git(cfg.REPO_DIR, ["worktree", "add", dir, branch]);
    try {
      // Fixed target — app/host/cluster are our constants, never the model's.
      await sh(path.join(dir, "deploy-instance.sh"), [cfg.TEST_APP, cfg.TEST_HOST, token], {
        cwd: dir,
        env: { ...process.env, MIREN_CLUSTER: cfg.CLUSTER },
        timeoutMs: 15 * 60 * 1000,
        onLine: (l) => onProgress(l),
      });
    } finally {
      await git(cfg.REPO_DIR, ["worktree", "remove", "--force", dir]).catch(() => {});
    }
    return { ok: true, host: cfg.TEST_HOST };
  };

  const p = deployLock.then(run, run); // run even if the previous deploy rejected
  deployLock = p.catch(() => {}); // don't leave the lock in a rejected state
  return p;
}
