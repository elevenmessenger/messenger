# 🤖 Single-machine bootstrap

Running the messenger behind the `lchat` router on one box (see
`docs/instance-router.md`). The Go side is a single static binary — no runtime.

```sh
# 1. copy the binary, then let the binary provision the box
scp lchat root@<box>:/opt/lchat/lchat
ssh root@<box> '/opt/lchat/lchat bootstrap'   # writes units + dirs, starts the router

# 2. add an instance (mints token + env file, starts it, registers + reloads)
ssh root@<box> '/opt/lchat/lchat add-instance chat.example.com'
```

`lchat bootstrap` embeds the unit files (source `deploy/systemd/`) and writes
them, creates `/data` + `/run/lchat`, and starts the router. To install by hand
instead: `scp deploy/systemd/*.service` to `/etc/systemd/system/`, drop a
`/etc/tmpfiles.d/lchat.conf` (`d /run/lchat 0710 root root -`), `daemon-reload`,
`systemctl enable --now lchat-router`.

- `lchat-router.service` — the front door (binds :80/:443, autocert HTTP-01).
- `lchat@.service` — an instance template; runs one instance on
  `/run/lchat/<host>.sock`, reading its token + config from `/data/<host>.env`.
- `lchat-bot@.service` — the optional per-instance Node sidecar (see Bots).
- Runs as root here so it can bind :80/:443; for a non-root user add
  `AmbientCapabilities=CAP_NET_BIND_SERVICE` to the router unit and a dedicated
  `User=`/`Group=` with matching ownership on `/run/lchat` + `/data`.

## Bots (sidecars)

The sidecar is **Node**, not the Go binary (it reuses `web/static/crypto.js` for
E2E — that's why it's Node), so a box that runs bots needs a Node runtime and the
`agent/` code + its deps:

```sh
# one-time per box: Node 24 + the sidecar source + deps
ssh root@<box> 'curl -fsSL https://deb.nodesource.com/setup_24.x | bash - && apt-get install -y nodejs'
rsync -a agent web/static root@<box>:/opt/lchat/      # sidecar imports ../web/static/crypto.js
ssh root@<box> 'cd /opt/lchat/agent && npm ci'

# per instance: mint the three agent invites + start the sidecar
# (API key via env, not a flag, so it doesn't leak into ps/shell history)
ssh root@<box> 'ANTHROPIC_API_KEY=sk-ant-... /opt/lchat/lchat add-bot chat.example.com'
```

`add-bot` mints an agent invite per identity (Claude / Eleven / Announcer) via the
instance's admin API — running `agent/mint-invite.mjs`, which reuses `crypto.js` so
the derived invite matches what the sidecar provisions with — writes
`/data/<host>-bot.env` (invites + session paths + optional `ANTHROPIC_API_KEY`),
and starts `lchat-bot@<host>`. Omit `ANTHROPIC_API_KEY` for a deterministic-only bot
(Eleven still welcomes new members + answers slash commands). Update a bot's code
with `systemctl restart lchat-bot@<host>` (it backfills on reconnect). Start the
**instance before** the sidecar so Eleven baselines the roster correctly.
