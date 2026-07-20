# 🤖 Preflight — "can I deploy right now?"

Before anything else, run the operator preflight. It answers in one command
what otherwise takes a crawl through `CLAUDE.md`, `CLAUDE.local.md`,
`docs/server-releases.md`, `docs/multi-edge-dev-cutover.md`, the vault's
`RUNBOOK.md`, and raw tofu source:

```sh
./deploy/doctor.sh              # everything
./deploy/doctor.sh release      # one section: tools|release|fleet|vault|dev
./deploy/doctor.sh --no-ssh     # local checks only, no box sessions
./deploy/doctor.sh --no-unlock  # never prompt (unlocks by default)
```

**On unlocking:** doctor prompts to unlock Bitwarden by default, because
"locked, so I can't tell you" is a non-answer — the point is to learn whether
the signing key is actually reachable. The session belongs to that one run: a
child process cannot export `BW_SESSION` back to the calling shell, so this
deepens the check and nothing more. With no tty there is nobody to prompt, so it
degrades to a warning rather than hanging; `--no-unlock` forces that path
deliberately. Making the *next* command work without a prompt is a separate job,
and belongs in the commands that use the key (`release.sh`).

It checks local tooling, the Bitwarden signing key, `gh` write access to the
releases repo, WireGuard + SSH + `lchat-operators` sudo on every box, and the
dev mesh's key/profile/firewall — then prints the fix under each failure. The
sops vault is checked too, but only ever as a **warning**: Phase 2 of
`BITWARDEN-MIGRATION.md` moved those secrets into Bitwarden, so a vault that
won't decrypt is a legacy inconvenience, not a blocker. That section retires
with Phase 3. Exit status is non-zero on hard
failures only, so it works as a gate in other scripts.

It is **read-only and never prints a secret**: `sops -d` output is discarded,
and credential checks assert reachability rather than value. Two caveats worth
knowing — the `fleet` section opens real operator SSH sessions, so it incurs a
why-entry in the access ledger (`web/status/ssh/`, use `--no-ssh` to avoid it),
and box aliases come from your `~/.ssh/config` (override with `LCHAT_BOXES`,
vault location with `LCHAT_VAULT_DIR`).

When a check's advice goes stale, fix it here rather than in prose — a script
that runs drifts loudly, where a document drifts silently.

# 🤖 Single-machine bootstrap

Running the messenger behind the `lchat` router on one box (see
`docs/instance-router.md`). The Go side is a single static binary — no runtime.

```sh
# 1. copy the binary, then let the binary provision the box
scp lchat root@<box>:/opt/lchat/lchat
ssh root@<box> '/opt/lchat/lchat bootstrap'   # writes units + dirs, starts the router

# 2. add an instance (mints token + env file, starts it, registers + reloads)
ssh root@<box> '/opt/lchat/lchat add-instance chat.example.com'

# 3. operator setup — the last thing the root session does before retiring itself:
#    create a named account per operator (groups lchat-operators + systemd-journal),
#    install deploy/sudoers-operators -> /etc/sudoers.d/lchat-operators (0440)
#    and deploy/lchat-env-install + deploy/lchat-svc -> /usr/local/sbin/ (0755),
#    add each operator's WireGuard peer, close public 22, and set
#    PermitRootLogin no (drop-in /etc/ssh/sshd_config.d/10-lchat-noroot.conf —
#    the 10- prefix wins sshd's first-match over the 50-hardening.conf default)
```

`lchat bootstrap` embeds the unit files (source `deploy/systemd/`) and writes
them, creates `/data` + `/run/lchat`, and starts the router. It also installs
the **public status collectors** — the SSH access ledger + fleet hardening
posture scripts (`deploy/{ssh-ledger-collect,hardening-posture}.sh`), their four
systemd units, and the static viewer pages (`web/status/*.html` + `status.css`,
into `/opt/lchat/status-pages/`) — and enables their 5-minute timers. These ride
the binary because a hardened box has no root shell to scp them onto (operator
SSH is WireGuard-only; `/opt/lchat` + `/etc/systemd/system` are root-owned). To
refresh just the collectors + pages on a live box without touching the router,
run `sudo -n /opt/lchat/lchat bootstrap --collectors-only` (allowlisted by
`deploy/sudoers-operators`) — no member-facing blip. The collector-generated
JSON (fleet/ssh/hardening/… data) stays mutable on the box; only the `.html` +
`.css` viewer assets are embedded. To install by hand instead: `scp
deploy/systemd/*.service` to `/etc/systemd/system/`, drop a
`/etc/tmpfiles.d/lchat.conf` (`d /run/lchat 0710 root root -`), `daemon-reload`,
`systemctl enable --now lchat-router`.

**Root SSH is for first bootstrap only.** After step 3, operators are named
users over the WireGuard tunnel, and root capability exists only through the
committed sudoers allowlist (`deploy/sudoers-operators`) — anything new that
needs root gets an allowlist line via a reviewed PR, never a root shell. The
full recipe (firewall, WireGuard peer configs, break-glass via the provider's
rescue console, the deadman revert pattern): `docs/instance-router.md
§ Hardening`.

- `lchat-router.service` — the front door (binds :80/:443, autocert HTTP-01).
- `lchat@.service` — an instance template; runs one instance on
  `/run/lchat/<host>.sock`, reading its token + config from `/data/<host>.env`.
- `lchat-bot@.service` — the optional per-instance Node sidecar (see Bots).
- Runs as root here so it can bind :80/:443; for a non-root user add
  `AmbientCapabilities=CAP_NET_BIND_SERVICE` to the router unit and a dedicated
  `User=`/`Group=` with matching ownership on `/run/lchat` + `/data`.

## Bots (sidecars)

The sidecar is the **same Go binary** as the instance — `lchat bot run` — so a box
that runs the server runs its bots with **no extra install** (no Node runtime). The
`lchat-bot@.service` template execs the instance's own versioned live symlink
(`ExecStart=/opt/lchat/live/%i bot run`), so a bot always runs the **same version
as its app**, and `deploy`/`update` restart it automatically when they move the
instance (`docs/instance-router.md § Bots`, § Auto-updating).

```sh
# per instance: mint the three agent invites + start the sidecar
# (API key via env, not a flag, so it doesn't leak into ps/shell history)
ssh root@<box> 'ANTHROPIC_API_KEY=sk-ant-... /opt/lchat/lchat add-bot chat.example.com'
```

`add-bot` mints an agent invite per identity (Claude / Eleven) via the
instance's admin API, writes `/data/<host>-bot.env` (invites + `LCHAT_BASE` +
`LCHAT_*_SESSION` paths + optional `ANTHROPIC_API_KEY`), and enables
`lchat-bot@<host>` — which reads all of that from the env file, so there's nothing
per-host to configure in the unit. Omit `ANTHROPIC_API_KEY` for a deterministic-only
bot (Eleven still welcomes new members + answers slash commands). Start the
**instance before** the sidecar so Eleven baselines the roster correctly.

> The Node reference sidecar (`agent/`) is kept on purpose as a runnable example;
> self-hosters who prefer it still need a Node runtime + `npm ci` in `/opt/lchat/agent`
> and point the unit's `ExecStart` at `node /opt/lchat/agent/agent.mjs`. The default
> deployment is Go.
