# 🤖 Awake-instance convergence: diagnosis + proposed fix

**Status: proposal for review.** This documents a known production gap — awake
hibernate-managed instances keep serving their old binary after a release ships
— and proposes the smallest safe fix. It touches the live-serving router path
that fronts every member space, so it is written for a human to approve before
any code lands.

## The symptom

After `release-server.sh ship` (or the hourly `lchat update run`) repoints an
instance's `live/<host>` symlink to a new binary:

- `lchat instances` / `lchat update status` show the **new** version.
- But `/api/version` over the instance's socket returns the **old** build.

Hibernating instances converge on their next wake; **awake** ones (anything
with an open WebSocket or recent traffic — notably every bot-sidecar-bearing
space, which never sleeps) serve the stale binary indefinitely. The reporting
surfaces all read the symlink target, so the fleet *looks* converged while it
isn't. (Confirmed live 2026-07-13: after promoting a release, `family`,
`test`, and `team` each served a different older build than the symlink named.)

## Why — the exact mechanism

An awake hibernate-flagged instance is a **child process of the router**, not a
`systemd` unit (`activator.go`: `activatorSvc.entries[host].proc`, an
`*exec.Cmd` via `childProc`). It's spawned once by `s3Backend.start`, which
execs `liveLink(host)` = `/opt/lchat/live/<host>` → `versions/<ver>/lchat`. **A
running child never re-reads the symlink** — that's the root of the gap.

The update path (`updater.go updatePass`) has two branches:

- **Unit-managed hosts** repoint the symlink *and* `systemctl restart` the unit
  (`deployHostVersion` in `control.go`) — so they converge immediately.
- **Hibernating hosts** (`updater.go` phase 2) do **only** `pointLive` — a pure
  symlink repoint, no signal to the running process. The code comment is
  explicit: *"a currently-AWAKE child keeps its old binary until it next
  sleeps (a running process doesn't follow the symlink)."*

`update status` (`runUpdateStatus`) and `lchat instances` both build their
"current" column from `liveVersion(host)` (`os.Readlink`), never from the
child's `/api/version` — hence the false "converged" reading.

### What already exists (and what doesn't)

- **#778** added the whole hibernating-repoint phase, `hibernatingPrefs`
  (parked-DB read), WAL-ownership repair, and the narrow `setVersions`.
- **#774** added parked-DB pref reads to `update status`.
- The "compare symlinks, never restart awake children" behaviour is
  `updater.go`'s symlink comparison + `deploy`'s hibernating branch — not a
  separate function.

**What does NOT exist anywhere:** a primitive that cycles an *awake* activator
child onto the new symlink. `lchat deploy <host> --version` also only repoints
for hibernating hosts (`control.go`, the `if rt.Hibernate` branch is a pure
`pointLive`). The only graceful cycle today is the heavyweight manual
`hibernateOff` → update → `hibernateOn` flip documented in
`docs/server-releases.md`.

## Why awake children aren't restarted (the design tension)

This is deliberate, for two real reasons:

1. **Dropped connections.** An instance is kept awake *by* in-flight work,
   including open WebSockets (idle = zero in-flight AND elapsed idle window,
   `activator.go`). Cycling an awake child cuts live WS/requests.
2. **The single-writer S3 lease.** Each wake acquires a per-host Litestream
   lease; a naive external `pkill` races the lease and can 502 within the
   router's dial-retry window (the sweep only reaps every `Idle/4`, ≤30s).

So "never converges" is the current cost of "never drop a live connection."

## The safe primitive that already exists

The activator's own stop **is** graceful: `childProc.stop` sends `SIGTERM`
(the instance's 10s drain), `SIGKILL` only on overstay; `beginStopLocked` →
`stop` takes the final S3 checkpoint, releases the lease, stops the sidecar
first, and deletes the entry — leaving the host **asleep**. The next request or
due-wake re-execs `liveLink(host)`, which now resolves to the **new** binary.
So a respawn-onto-new-symlink path exists; it's just **lazy (next request), not
triggered by a ship.**

## Proposed fix (smallest safe change)

Make a ship **trigger the existing graceful stop** for awake hosts, gated so it
never drops a live connection:

1. **Add the router control channel.** `router.go` already flags it —
   *"add-instance/deploy will also trigger this via the control socket in a
   later step."* Add a per-host `cycle <host>` verb to that control socket.
2. **Add `activatorSvc.cycle(host)`.** Under `a.mu`, if the host's entry is
   `actAwake` **and `e.inflight == 0`**, call the already-graceful
   `beginStopLocked(e)`. If `inflight > 0`, do nothing and let the ordinary
   idle sweep take it later — turning "never converges" into "converges within
   one idle window" **without ever cutting an open WebSocket.** Optionally kick
   a request-less re-wake (mirroring the due-wake path) so the first post-cycle
   request isn't cold.
3. **Call it from the repoint sites.** After a successful `pointLive` in
   `updatePass` phase 2 and `deploy`'s hibernating branch, fire `cycle(host)`
   for hosts the router reports awake.

This **reuses** the graceful stop (SIGTERM drain + checkpoint + lease release)
and the wake path (re-reads the symlink) — it extends the convergence
machinery rather than duplicating it.

### Exclusions

- **Pinned canaries** — already skipped upstream (`prefs.Pin`); the cycle must
  keep honouring it.
- **Unit-managed (non-hibernating) hosts** — not activator children; they
  already converge via `systemctl restart`. `cycle` applies only to
  `rt.Hibernate` hosts.
- **Bot-sidecar spaces are the PRIMARY target, not an exclusion** — the sidecar
  is stopped-first and re-spawned on wake, so cycling is sidecar-safe. This is
  exactly the case the manual flip-off flow exists to handle today; this change
  automates it.

## The open decisions for review

1. **Gate policy.** `inflight == 0` only (never touch a busy instance — safest,
   but a permanently-busy space still lags) vs. a bounded drain (cycle after
   draining WS with a grace deadline — converges everything but can drop a
   long-lived WS). Recommendation: start with `inflight == 0` — it makes the
   common case (idle-ish member spaces) converge promptly with zero connection
   loss, and leaves the always-busy case to the existing manual flip.
2. **Control-channel surface.** This adds the first per-host *command* into the
   live router (today it only takes SIGHUP-reload + SIGTERM-shutdown). That's
   new attack surface on the process fronting every space — worth a deliberate
   look at auth (it's a root-only local socket, same trust as the control
   daemon).
3. **Urgency.** The supply-chain bake window already holds new releases 72h
   before member spaces auto-apply, and the lazy next-wake path does eventually
   converge most spaces. So this is a *latency/observability* fix (make
   `status` honest, make always-awake spaces converge without manual work), not
   a correctness emergency.

## Interim mitigation (no code)

Until this lands, the honest operator move after a ship is to **verify
`/api/version` over the socket** (not trust the `status` column) and, for a
space that must converge now, use the documented flip:
`lchat hibernate <host> --off` → update → `--on`. `status` should probably also
grow a `--probe` mode that reads each socket's `/api/version` so the false
"current" reading stops misleading operators — a small, safe, independently
shippable first step.
