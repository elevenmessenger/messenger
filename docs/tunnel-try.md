# 🤖 `lchat try` — the one-command trial tunnel

`lchat try` is the zero-setup way to experience a real, self-run Eleven
space: download the binary, run one command, get a public
`https://try-<slug>.11relay.com` address serving a full instance from your own
machine — through NAT, with no inbound ports, no DNS record, no certificate,
and no root. Stop the command and the address retires; the space's data stays
in `./lchat-try.db`.

```sh
curl -LO https://github.com/elevenmessenger/releases/releases/download/server/lchat-linux-amd64
chmod +x lchat-linux-amd64
./lchat-linux-amd64 try
```

It prints two links: the space's address, and a one-time setup link that makes
you its admin (the same conversational setup a hosted space gets).

## How it works

Two halves, both in the single binary (`internal/tunnel/`):

- **The client** (`lchat try`) starts a normal local instance (a subprocess
  running the ordinary single-instance path against `lchat-try.db`), then
  dials out to the gateway over one **control WebSocket**
  (`wss://tunnel.11ch.at/api/tunnel/register`). The gateway assigns
  `try-<slug>.11relay.com` and sends `{"type":"ready","host":…}`. For every
  backend connection the public side needs, the gateway sends
  `{"type":"dial","id":…}` and the client dials back one **data WebSocket**
  (`/api/tunnel/conn/<id>`), which both ends treat as a plain byte pipe
  (`websocket.NetConn`) spliced to the local instance's TCP port. Ordinary
  HTTP/1.1 flows through it — including WebSocket upgrades, which is what
  makes the chat itself work through the tunnel unmodified.
- **The gateway** (`lchat tunnel serve`) routes by Host itself: its control
  host gets the register/conn endpoints, a live tunnel's name is
  reverse-proxied down that tunnel. How a name *reaches* it is the one thing
  that differs between its two hosting modes (`--routes`, env
  `LCHAT_TUNNEL_ROUTES`):
  - **`catchall` — a Carloku app (`eleven-tunnel`).** The platform routes
    every `*.11relay.com` name to the one instance through a wildcard
    catch-all domain claim, under one wildcard certificate, so the gateway
    publishes nothing per tunnel. A name with no live tunnel gets a 404.
    The relay claims live in the instance's own database (`--db`, which the
    platform passes, replicates and can seed). `/healthz` answers
    `ok <build>` on any name that can't be a tunnel.
  - **`registry` — a router box (unit `lchat-tunnel.service`)**, how it ran
    on elevenbox. It listens on `/run/lchat/tunnel.sock` behind the ordinary
    router and publishes each live tunnel as a plain registry route
    (`kind=service`, `host=try-…`, `socket=/run/lchat/tunnel.sock`), so the
    router needs no tunnel awareness: TLS comes from the router's wildcard
    cert, and routing is the same host→socket lookup every instance uses.
    The router notices new routes via its registry watcher (a
    `PRAGMA data_version` poll every 2s), so the unprivileged gateway never
    needs rights to signal anything.

The E2EE story is unchanged: what crosses the tunnel is the same
already-ciphertext traffic the router fronts for every instance. The gateway
can see exactly what the router can see — nothing readable.

## Why single-label slugs, on their own domain

`try-x7k2m.11relay.com`, not `x7k2m.try.11relay.com`: TLS wildcards match one
label, so a nested scheme would need its own wildcard cert and DNS; the
prefix gets the same effect for free. Trials started out under `11ch.at`
(the fleet's own wildcard) and moved to `11relay.com` with relay mode:
tunnelled content is run by whoever runs `lchat try`, and a dedicated domain
keeps its reputation off the domain real spaces live on. The `try-` and `r-`
prefixes still tell a trial from a relay at a glance.

## Operations

- **On Carloku** (the fleet's home for it): `./deploy/ops carloku service
  plan|app|env|cutover|rollback|retire tunnel` (`deploy/ops-carloku-service.sh`).
  The app is `eleven-tunnel`, one instance; its bundle is configuration only
  (`LCHAT_SERVICE=tunnel`, `LCHAT_TUNNEL_ROUTES=catchall`, the host and
  domains, the relay cap); `11relay.com` is attached `--wildcard --catchall`
  and `tunnel.11ch.at` as a plain name; edge protection on the app is
  record-only, because a bot challenge can't answer a tunnelled WebSocket
  (the gateway's own limits below are the policy). The cutover seeds the
  instance from the box's claims (`lchat service snapshot tunnel`): relays
  reconnect within ~32s of the old unit stopping and keep their names; live
  trials end then, by design.
- **On a router box:** `systemctl enable --now lchat-tunnel`, then route its
  control host once: `lchat add-service tunnel.11ch.at --socket
  /run/lchat/tunnel.sock`. (Bootstrap installs the unit everywhere; it's inert
  until enabled.)
- **Config** (env, or the matching flags): `LCHAT_TUNNEL_ROUTES`
  (`registry`|`catchall`), `LCHAT_TUNNEL_HOST`, `LCHAT_TUNNEL_DOMAIN`,
  `LCHAT_TUNNEL_SOCKET`, `LCHAT_TUNNEL_MAX` (`--max`, default 50 concurrent
  tunnels), and the relay settings in `docs/relay-mode.md`. On a router box
  they live in `/data/tunnel.env` (optional); on Carloku, in the app's
  bundle.
- **Guardrails:** 5 new tunnels per IP per hour, 50 concurrent tunnels, 32
  concurrent connections per tunnel, 24-hour lifetime, dial-back timeout 15s.
  And the door check: before a hostname goes public — and every 10 minutes
  after — the gateway probes the tunnelled backend through the tunnel
  (`GET /api/version`) and refuses anything that isn't an Eleven instance,
  so the trial domain never lends its name (or its TLS) to arbitrary
  content. This is a trial surface, not free hosting — the limits say so
  politely.
- **Kill switch:** on a router box, `lchat tunnel kill try-<slug>.<domain>`
  removes the route (the router stops serving it within seconds);
  `systemctl restart lchat-tunnel` additionally drops every live tunnel
  connection. On Carloku there is no per-name route to remove: restarting
  the instance drops every live tunnel (relays reconnect, trials end), and
  there is no verb yet for cutting one tunnel or forgetting one claim there.
- **Cleanup is automatic:** in registry mode a tunnel's route is removed when
  its client disconnects; on gateway restart, leftover `try-%` rows pointing
  at its socket are swept. `lchat instances` will show live trials as
  `service` rows — transient by design. In catch-all mode there is nothing to
  clean up.
- **Self-hosters** can run their own gateway behind the router with a
  wildcard domain, or behind any reverse proxy that sends a whole wildcard
  domain to one socket (`--routes catchall`); `lchat try --gateway
  https://tunnel.your.domain` points the client at it.

## Honest limits

- A trial's address dies with the process (or at 24h). `lchat try` again
  mints a fresh address; the data in `lchat-try.db` persists, but members'
  saved links won't follow it. The printed copy says so — a keeper space
  should graduate to a real install (`docs/self-hosting.md`).
- The gateway is a relay for one machine's trial, not a CDN: throughput is
  whatever the trial machine's uplink gives it.
