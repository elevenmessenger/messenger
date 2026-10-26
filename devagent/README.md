# Dev agent

Ask a bot in chat for a feature; it branches, edits, runs the tests, and opens a
PR — and, when enabled, deploys that branch to the throwaway instance so you can
try it on a real device. Design + rationale: **`docs/dev-agent.md`**.

It's a normal E2EE member (like `agent/`) but a **separate app / trust domain**:
it joins only the thread(s) you add it to, and its powers (push, deploy) live in
its own env, never on the lchat server.

## Try it locally (recommended first)

Your Mac already has `git`, `gh`, `go`, and `miren` authenticated — so the fastest
way to try it is to run it here, pointed at the **test** instance.

**Prereqs:** Node ≥ 20, this repo checked out with its `origin` remote, `gh auth
status` logged in to `elevenmessenger/messenger`, and an `ANTHROPIC_API_KEY`.

1. **Mint an identity.** In the test instance's admin console
   (`https://test.luan.chat/admin#token=…`) → *Add an agent* → create one named
   **Dev** and copy the invite link. You need the part **after the `#`** (the
   secret fragment).

2. **Install + provision:**
   ```sh
   cd devagent
   npm install
   LCHAT_BASE=https://test.luan.chat LCHAT_INVITE='<fragment-after-#>' npm run provision
   ```
   Writes `devagent/session.json` (the bot's identity — keep it secret).

3. **Add it to a thread.** In the app, start a **DM** with the new "Dev" member
   (or add it to a small private group).

4. **Run it** (from the repo so it works against this checkout):
   ```sh
   LCHAT_BASE=https://test.luan.chat ANTHROPIC_API_KEY=sk-ant-... npm start
   ```

5. **Ask for something** in that DM:
   > add a short "beta" note under the group name on the chat header

   It replies *"On it…"*, works for a few minutes, then posts the PR link. It
   builds from `origin/main` in an isolated worktree — your working tree and
   uncommitted changes are untouched.

### Enable deploy-to-test

Off by default. To let *"deploy to test"* redeploy the last branch it built to
`test.luan.chat` (reusing test's admin token, so its links survive):

```sh
LCHAT_BASE=https://test.luan.chat ANTHROPIC_API_KEY=sk-ant-... \
  DEVAGENT_ALLOW_DEPLOY=1 npm start
```

Then, after it opens a PR: **"deploy to test"** → it deploys and replies with the
live URL. Uses your local `miren` auth (cluster `luanchat`). Never targets a real
instance.

## Environment

| Var | Required | Default | Notes |
|---|---|---|---|
| `LCHAT_BASE` | ✅ | — | Instance the control thread lives on, e.g. `https://test.luan.chat` |
| `ANTHROPIC_API_KEY` | ✅ | — | Model billing — the agent's own key |
| `LCHAT_INVITE` | first run | — | Fresh agent-invite `#fragment`; ignored once `session.json` exists |
| `DEVAGENT_NAME` | | `Dev` | Roster name + the `@mention` it answers to |
| `DEVAGENT_MODEL` | | `claude-opus-4-8` | Coding model |
| `DEVAGENT_REPO` | | repo root | The git checkout to work in |
| `DEVAGENT_WORKSPACE` | | `/tmp/devagent-work` | Scratch dir for per-request worktrees |
| `DEVAGENT_BASE_BRANCH` | | `main` | Branch PRs target |
| `DEVAGENT_THREAD` | | — | Pin to a single control thread id (else: any thread it's added to) |
| `DEVAGENT_ALLOW_DEPLOY` | | off | `1` enables `deploy to test` |
| `DEVAGENT_TEST_APP` / `_HOST` | | `test` / `test.luan.chat` | Deploy target (throwaway only) |
| `MIREN_CLUSTER` | | `luanchat` | Cluster for deploys |
| `DEVAGENT_TEST_ADMIN_TOKEN` | | — | Optional; else recovered via `miren env get` at deploy time |

## Safety model (see `docs/dev-agent.md`)

- **PR-only.** It opens PRs; you squash-merge. It never merges or touches `main`.
- **Deploy is test-only.** App/host are our constants — never the model's choice;
  a real instance is unreachable.
- **Scoped tools are the boundary.** `allowedTools` in `config.mjs` lets it run
  `git`/`gh pr`/`go test`/etc. and nothing else; `rm`, `curl`, `miren`, and web
  access are denied.
- **Its own creds.** Model key, GitHub token, Miren access live in this app's env,
  never on the lchat server.

## Hosted (Miren app) — starting point

`Dockerfile.devagent`, `.miren/devagent.app.toml`, and `deploy-devagent.sh` deploy
it as its own Miren app (Node + git + gh + go, repo cloned to the `/data` disk via
`GITHUB_TOKEN`). Enabling deploy-to-test in the hosted case additionally needs
`miren` authenticated **inside** the container — do that only after you've settled
the credential-scoping decision in `docs/dev-agent.md` § Deploy. Try locally first.
