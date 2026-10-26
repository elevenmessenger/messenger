# Dev agent (ask-the-bot-for-a-feature)

Status: **built** — the scaffold is in `devagent/` (try it locally:
`devagent/README.md`). This doc captures the design and rationale for giving a
bot the ability to take a feature request in chat and actually do the work —
branch, edit, open a PR, and (only when told) deploy to the throwaway instance.
Reuses the existing sidecar machinery (`agent/`) but runs as its **own** app for
the trust reasons below.

## The idea

Message a bot in a private thread — *"add a dark-mode toggle to the composer"* —
and it runs a Claude Code–style agent loop against a checkout of this repo:
reads the code, makes the change, runs the tests, pushes a branch, opens a PR,
and replies with the link. Same way you're driving Claude Code today, but the
trigger is a chat message instead of a terminal.

```
chat message ("@Dev add a dark-mode toggle")
   → Agent SDK query() against a fresh git worktree
       tools: Read/Edit/Write/Glob/Grep + Bash(git *) / Bash(gh pr *) / Bash(go test *)
   → branch, edit, `go test ./...`, push, `gh pr create`
   → reply in the dev thread with the PR URL
   (deploy to test.luan.chat only on an explicit follow-up: "@Dev deploy to test")
```

## From the user's side

In the chat, "Dev" is just another member with a `BOT` tag, sitting in one
private thread (a DM, or a small group with you) — E2EE like any other thread.

1. **Ask.** *"@Dev add a dark-mode toggle to the composer settings."*
2. **Ack.** Dev shows a typing hint, then a one-liner: *"On it — branching from
   `main`, I'll open a PR."* (Behind it: a fresh worktree, `query()` started.)
3. **Work.** It edits, runs `go test ./...`, and either:
   - **succeeds** → *"Opened **PR #123** &lt;link&gt; — adds a dark-mode toggle;
     tests pass."*
   - **can't / unsure** → says so and stops (*"tests fail on X — haven't pushed;
     want me to try Y?"*). It never pushes a broken branch.
4. **Iterate** (optional). *"@Dev also default it to the system setting"* →
   another commit on the same branch, new reply.
5. **Preview** (optional). *"@Dev deploy to test"* → deploys that branch to
   test.luan.chat and replies *"Live at https://test.luan.chat — try it on your
   phone."* Only ever test; never a real instance.
6. **Ship.** You review the PR and squash-merge it yourself. Releasing to
   family / friends / paulca stays a human step from `main` — the bot doesn't
   merge and doesn't touch prod.

From your side it's the Claude Code loop you're using now, addressed as a chat
message and answered with a PR link.

## The API: Claude Agent SDK

The engine is the **Claude Agent SDK** (`@anthropic-ai/claude-agent-sdk`, same
Node runtime the sidecar already uses) — the Claude Code agent loop as a library.
One entry point, an async generator you iterate and stream back into the chat:

```js
import { query } from "@anthropic-ai/claude-agent-sdk";

for await (const message of query({
  prompt: instruction,          // the decrypted chat request
  options: {
    cwd: worktreePath,          // a fresh git worktree (see Isolation)
    permissionMode: "acceptEdits",
    allowedTools: [
      "Read", "Edit", "Write", "Glob", "Grep",
      "Bash(git *)", "Bash(gh pr *)", "Bash(go test *)", "Bash(node --check *)",
    ],
    disallowedTools: ["Bash(rm *)", "Bash(curl *)", "WebFetch", "WebSearch"],
    canUseTool: async (req) => { auditLog(req); return { approved: true }; },
  },
})) {
  // stream progress into the thread (typing hints / interim notes), collect the PR URL
}
```

Read/Edit/Write/Bash/Glob/Grep are built in — there's no agent loop to write.
The `allowedTools` list **is** the security boundary: prefix-scoped `Bash(...)`
rules mean the agent can commit and open PRs but literally cannot `rm`, `curl`,
or run anything not named. Add a `PreToolUse` hook for the audit log and a
wall-clock timeout on the `query()` call so a run can't wander forever.

No MCP server needed for GitHub or the build — the box already has `git`, `gh`,
and `go` installed and authenticated; scoped `Bash` rules are simpler than
wrapping them. (Miren is the exception — see Deploy.)

## Why it's a *separate* app, not another identity in `agent/`

`docs/bots.md` is explicit: the sidecar's host is a high-value target because it
"transiently holds all their plaintext + keys" for every thread its bots are in.
That process must stay **read-only w.r.t. the outside world** — it can talk in
chat, nothing else.

A dev agent that can push code and deploy is a *different* high-value target. If
you merge the two, one compromise reads every private message **and** pushes
malicious code **and** deploys it. Keep the trust domains apart:

| | Chat sidecar (`agent/`, exists) | Dev agent (this doc, new) |
|---|---|---|
| Joins | every thread its bots are in | **one** private dev thread, nothing else |
| Plaintext exposure | all conversations | just the dev channel |
| Powers | post encrypted replies | git push, `gh pr`, deploy-to-test |
| Prod creds on host | none | GitHub PAT (scoped), Miren (test only) |

So the dev agent is its own Miren app (or its own small host) with its own
identity, and it decrypts **only** the dev thread. It never sees family /
friends / paulca traffic.

## What it reuses from `agent/`

The E2EE plumbing is already written and correct — reuse it verbatim:

- `provision.mjs` — headless join from an invite `#fragment` → `session.json`
  (keypair + device token on the `/data` disk). Provision the dev identity into
  a dedicated "Dev" thread only.
- `config.mjs`, `web/static/crypto.js` — same import layout as the sidecar
  (`Dockerfile.agent` keeps `../web/static/crypto.js` next to the app).
- The connect / reconnect / decrypt loop from `runtime.mjs`. The only real
  change is `reply()`: instead of one `messages.create()` call, gate on trigger
  and run a `query()` against a worktree, streaming progress back as messages.

New pieces: `@anthropic-ai/claude-agent-sdk` in `agent/package.json`, and a
fatter image (`Dockerfile.devagent`) that also installs `git`, `gh`, and `go`,
clones the repo, and mounts a workspace disk.

## Configuration — where each piece lives

Existing bots split config two ways (`docs/bots.md`): **engine** config (API key,
base URL, invite, session) lives in the sidecar's own Miren deploy env + disk and
is server-blind; **behaviour** config (persona / model / docs / listen) lives
server-side in `bot_configs`, editable from the admin console. The dev agent
**deliberately does not use the server-side path** — its "behaviour" *is*
capability, and capability must not be editable from a server surface.

So everything it needs is operator-owned, in two places, and **none of it touches
the lchat server**:

| Config | Lives in | Why not the server |
|---|---|---|
| GitHub PAT · Miren identity · test admin token · `ANTHROPIC_API_KEY` · repo URL · cluster · `allowedTools`/`disallowedTools` · deploy on/off | dev-agent app's **deploy env** (`deploy-devagent.sh -e …`) | the E2EE model assumes the server can be popped ("if the server is compromised, the attacker gets nothing"); deploy/push creds in server-side config would hand a server compromise the ability to ship code |
| Identity + which control thread it listens in | dev-agent's **`/data` disk** (`session.json`), fixed at provision time via an invite | same as every bot — the private key never leaves the disk |
| Coding persona / effort (soft, optional) | the dev-agent **repo/env**, not `bot_configs` | keeps the admin console from becoming a capability-escalation surface |

It is therefore **not** an instance/roster feature you toggle per instance. It's a
standalone app deployed once, pointed at one control thread, configured entirely
via its own deploy env — the same channel as the sidecar's `ANTHROPIC_API_KEY`,
never the lchat DB.

## Isolation: one git worktree per request

Several requests may land at once, and the main checkout is shared. Give each
request its own worktree so runs never collide (mirrors the repo rule to "always
do PR work in a git worktree"):

```
git worktree add /work/req-<id> -b dev-agent/<slug> origin/main
# run query() with cwd=/work/req-<id>
# on success: gh pr create ; then git worktree remove /work/req-<id>
```

`origin/main` is pulled fresh per request so the agent always branches from tip.

## Guardrails (the load-bearing part)

Given the E2EE ethos and that this bot can touch prod-adjacent surfaces:

- **PR-only by default.** The agent opens a PR against `main`; a human
  squash-merges (`gh pr merge --squash --delete-branch`) — the existing repo
  workflow, unchanged. No auto-merge.
- **Deploy is a separate, explicit action.** Never part of the feature flow. Only
  on a distinct command (`@Dev deploy to test`), and only ever to
  **test.luan.chat**. `canUseTool` hard-rejects any `miren`/deploy invocation
  whose target isn't the throwaway — family / friends / paulca are never
  reachable.
- **Secrets stay off the sandbox.** The GitHub PAT rides the `Bash(gh …)` /
  `git push` path via the host's own auth; Miren creds live host-side behind a
  custom tool or the orchestrator, never in the agent's env or prompt (they'd
  persist in history).
- **Fine-grained GitHub PAT** — `elevenmessenger/messenger` contents + PRs only,
  not the org.
- **Audit + timeout** — `PreToolUse` hook logs every tool call; a wall-clock cap
  on each `query()` kills runaway runs. Errs toward doing nothing.
- **One control thread.** The agent only acts on its dedicated thread; a request
  anywhere else is ignored. (Same trigger discipline as `replyTrigger` in
  `runtime.mjs`.)

## Deploy: branch-to-test preview

Deploy means one thing for the agent: push the **branch it just built** to
**test.luan.chat** as a live preview, so you can try the feature on a real device
before merging. `deploy-instance.sh` builds from a directory, so deploying the
request's worktree = running the script from that worktree. Real instances
(family / friends / paulca) are **never** touched by the agent — they keep the
repo rule (deploy from `main` after a human squash-merge).

There are two independent boundaries to configure.

### 1. Against the *model* — deploy is an orchestrator command, not a tool

The model gets **no deploy capability at all**. Deploy is a chat command the
orchestrator recognizes (`"deploy to test"`) and runs itself — the agent's
toolset never includes miren, and `disallowedTools` blocks bare `Bash(miren *)`
so it can't shell to it either. When it fires, the orchestrator redeploys the
**last branch it built in that thread**, behind a serialize lock:

```sh
MIREN_CLUSTER=luanchat ./deploy-instance.sh test test.luan.chat "$TEST_ADMIN_TOKEN"
```

App + host are our constants, never the model's output. (An in-agent
`deploy_to_test()` custom tool would also work; a plain orchestrator command is
strictly less capability to hand the model, so that's what shipped.)

Two mechanics that bite if ignored:

- **Reuse the token.** Omitting it mints a new random admin token and invalidates
  test's saved admin link (CLAUDE.local.md). Fetch once at startup and pass it
  every deploy: `miren env get LCHAT_ADMIN_TOKEN -u -a test -C luanchat`.
- **Serialize deploys.** test is a single fixed-concurrency instance; rapid
  redeploys strand the disk lease (`docs/bots.md` gotcha #3). One in-flight test
  deploy at a time — a mutex around the tool.

### 2. Against *host compromise* — the Miren credential (the real decision)

To deploy, the host needs a Miren cluster identity. By default that same identity
can deploy **or delete any app** in `luanchat` — and `miren app delete` wipes the
disk. So the open question is how tightly to scope it, best first:

1. **Scoped Miren identity.** If Miren identities can be permission- or app-scoped,
   mint one that may only deploy `test` and add it with
   `miren cluster add -i <scoped-identity>`. **Verify Miren's auth model supports
   this — it's the deciding factor.**
2. **Separate deploy runner.** Keep Miren creds off the coding host entirely: the
   agent posts "ready to deploy PR #N", and a tiny single-purpose service (its own
   host, its own identity, one hardcoded command) performs the test deploy.
   Strongest isolation, more moving parts.
3. **Wrapper-only (pragmatic default).** Miren creds on the host, but the sole
   invocable path is the fixed `deploy_to_test()` wrapper above. Stops the model
   from targeting anything else; does **not** protect against someone who pops the
   host — the blast radius there is "can deploy/delete cluster apps." Mitigate
   with alerting on any deploy the tool didn't originate.

Start with (3) unless (1) is available; move to (2) if the blast radius worries
you. Either way the deploy credential and the token live host-side — never in the
sandbox env or the agent's prompt.

## Open questions

- **Where it runs.** A Miren app (like the sidecar) needs git/gh/go + a workspace
  disk in the image — doable but fatter. Alternatively a dedicated small host, or
  Anthropic-hosted **Managed Agents** with the repo mounted as a
  `github_repository` resource (Anthropic runs the sandbox; deploy still bridges
  to us via a custom tool). Start self-hosted; revisit Managed Agents if the
  compute becomes a chore.
- **How much to stream.** Full tool-by-tool narration vs. a start / done + PR
  link. Probably: a "…working" typing hint, then a single reply with the PR URL
  and a one-line summary.
- **Model.** `claude-opus-4-8` at `xhigh`/`high` effort for the coding runs
  (the sidecar already defaults to opus-4-8).
- **Concurrency cap.** Bound in-flight worktrees so a burst of requests can't
  exhaust the box.

## Built — try it (`devagent/`)

The scaffold exists. Layout:

- `devagent/devbot.mjs` — entry: E2EE member, WS loop, dispatch (mirrors
  `agent/runtime.mjs`; joins only threads it's added to, `@Dev`/DM triggers).
- `devagent/runner.mjs` — `runFeature()` (worktree → `query()` → PR) and
  `deployToTest()` (serialized, fixed-target).
- `devagent/config.mjs` — the tool boundary + all env config.
- `devagent/provision.mjs` — headless join (self-contained; reuses only `crypto.js`).
- `Dockerfile.devagent` · `.miren/devagent.app.toml` · `deploy-devagent.sh` — the
  hosted path (repo cloned to `/data` at boot via `GITHUB_TOKEN`).

**Try it locally** (fastest — your Mac already has `git`/`gh`/`go`/`miren` authed):
see `devagent/README.md`. In short: mint a "Dev" agent invite on test, `npm run
provision`, start a DM with it, `npm start`, then ask it for a change. Deploy is
off until `DEVAGENT_ALLOW_DEPLOY=1`.

Verified so far: deps install, all modules import (incl. the Agent SDK + shared
`crypto.js`), boot path runs. Not yet exercised end-to-end against a live instance
— that needs an invite + `ANTHROPIC_API_KEY`.
