# 🤖 Handoff — `deploy/doctor.sh`

Branch `worktree-ops-doctor` · draft PR **#1190** · 6 commits, tree clean,
remote in sync.

> **Delete this file before merging.** It is session state, not documentation.
> Environment specifics (box addresses, hostnames, operator IPs) are
> deliberately absent — per `CLAUDE.md` they live in the gitignored
> `CLAUDE.local.md`, and this file is committed.

## What it adds

`./deploy/doctor.sh` — a read-only operator preflight answering "can I actually
deploy right now?" in one command instead of six documents.

```sh
./deploy/doctor.sh              # everything
./deploy/doctor.sh release      # one section: tools|release|fleet|dev
./deploy/doctor.sh --no-ssh     # local only, no box sessions
./deploy/doctor.sh --no-unlock  # never prompt (unlocks by default)
```

Checks local tooling, the Bitwarden signing key, `gh` write access to the
releases repo, WireGuard + SSH + `lchat-operators` sudo per box, and the dev
mesh's key / AWS profile / firewall — printing the fix beneath each failure.
Non-zero exit on hard failures only, so it works as a gate.

Two invariants it holds: it **never prints a secret** (checks assert
reachability, never value; the unlock captures its session token into a variable
without displaying it) and it **never mutates** (every remote command is a read).

Plus `deploy/README.md § Preflight` and a `CLAUDE.md` deploy principle pointing
at it, with the convention that stale advice gets fixed *in the script*.

## Why

Answering that question currently means traversing `CLAUDE.md`,
`CLAUDE.local.md`, `docs/server-releases.md`, `docs/multi-edge-dev-cutover.md`,
the operator vault's `RUNBOOK.md`, and raw tofu source. Four of those had
drifted from reality, and two real hazards were documented nowhere. Prose drifts
silently; a script that runs drifts loudly.

## Decided: build the whole `ops` surface

Naming is settled — **all the proposed verbs are to be built**, so the umbrella
earns its keep. Rename to a dispatcher with `doctor` as verb one:

```sh
./deploy/ops                    # no args: list the verbs (the discoverability fix)
./deploy/ops doctor
```

`doctor.sh` stays as the implementation and the dispatcher delegates, so each
verb remains a readable standalone script — which the outlive-AI rule wants —
while there is one name to remember. (Alternatives considered: `./ops` at repo
root, arguably more discoverable; Node under `tools/`, rejected because operator
scripts shouldn't need a runtime.)

**Ship as small sequential PRs, not one big one** (`CLAUDE.md § Branches`). The
dispatcher + `doctor` rename first, then a verb per PR.

### The verbs

Each wraps machinery that already exists. The value is one entry point, credential
fetch handled, and the hazards encoded rather than documented.

**`ops publish "notes"`** — wraps `deploy/release.sh`.
Needs the Bitwarden signing key, `gh` write access, clean `main`, `go`, `jq`.
Should **unlock Bitwarden itself** rather than failing when locked (see
Follow-ups). Refuses on a dirty tree. Note there are only three channels —
`edge` / `beta` / `stable`; **there is no `dev` channel**, and `release.go`
rejects `dev` as a version string.

**`ops promote <ver> edge|beta|stable`** — wraps `release-server.sh promote`.
Local-only, re-signs the channel manifest. Same key as publish.

**`ops ship`** — wraps `release-server.sh ship`. The only SSH step in the release
path; loops `lchat update run` / `update status` until every un-pinned instance
is current, with a 10-minute deadline. Needs no signing key.

**`ops canary create|deploy|destroy|list <slug>`** — wraps the router box's
`lchat` control binary over SSH (`add-instance` / `deploy --pin` / `remove
--stop`). Encode the rules that currently live only in prose:
- canaries are `test-<slug>` on the wildcard domain, so no DNS step is needed;
- **always `--pin`**, or the hourly auto-updater will move the instance out from
  under the session;
- `destroy` must also delete the instance's `/data` files (removal deliberately
  leaves them — right for real instances, wrong for a canary) and disable any
  bot unit;
- canary admin tokens are deliberately stored nowhere and die with the session;
- fleet-wide operations must skip `AUTO=pinned` rows — those are other people's
  live canaries.

**`ops dev plan|deploy`** — the two-node dev mesh (`docs/multi-edge-dev-cutover.md`).
*Not* a release channel and *not* tofu-driven: deploying is scp + stage + swap.
`plan` wraps `tofu plan` with the AMI-replacement guard below. Needs the dev AWS
profile + DNSimple token, and SSH to the dev boxes (currently blocked, see
Credential state).

**`ops doctor`** — built. Should grow a check per new verb's prerequisites as
each lands, so the preflight stays honest.

## Still open: the SSH access ledger

Building and testing `doctor` opened real operator SSH sessions into both fleet
boxes. `RUNBOOK.md § Box access` requires a why-entry in `web/status/ssh/` per
session. Everything run was read-only (`lchat instances`, `id`, `groups`), but
the rule is per-session, not per-mutation. Either write the entry or consciously
skip it. **Every verb that touches a box inherits this obligation** — worth
deciding whether `ops` should emit or even draft the ledger entry itself.

## Known unverified

**The interactive unlock prompt has never been executed.** Every automated run
took the no-tty path, which deliberately degrades to a warning instead of
prompting — so the suite was green while the primary path was broken. That is
exactly how the one shipped bug got through: `bw unlock` writes its
master-password prompt to **stderr** and the session token to stdout, and an
early `2>/dev/null` swallowed the prompt, leaving the script silently waiting on
stdin and appearing hung. Fixed in `0dbb2a1`-era commit "fix doctor hanging on
the bitwarden unlock prompt", and confirmed empirically (stdin closed → stderr
carries `Master password:`, stdout empty).

**Still wants one manual run** in a real terminal to confirm the prompt appears
and the signing-key check passes. That is the last unexercised branch.

Also bounded by design, not oversight: the AWS profile check confirms the
profile *exists*, not that its credentials work (`aws sts get-caller-identity`
would be the deeper version).

## Follow-ups worth doing next

- **`release.sh` auto-unlock — do this first, it is the pattern.** It currently
  just fails when the vault is locked, for the same non-reason doctor used to.
  Unlocking internally is what delivers "run one script, it sorts the
  credentials out" — the whole point of the exercise. It inherits doctor's
  tty-degradation logic (no tty → degrade, never hang) and the stderr lesson
  below. Every verb that needs a credential copies this shape.
- **Doc drifts found but not fixed** (each is a one-liner, deliberately kept out
  of this PR to keep it reviewable):
  - `deploy/release.sh` header claims `bw` prompts to unlock when locked — it
    does not, inside a command substitution.
  - The operator `RUNBOOK.md` still says the release signing key is "1Password
    only"; superseded, and its own migration doc already notes this.
  - `CLAUDE.local.md` still describes the pre-hardening root-SSH model.
  - The `RUNBOOK.md` never mentions the dev mesh at all.

## Two hazards the script now encodes

Both were undocumented anywhere before this session:

- **The dev-mesh security group admits a single `/32`** (`ssh_ingress_cidr` in
  `infra/dev-mesh/compute.tf`, `type = string`). Being outside it looks exactly
  like a dead box rather than a refused connection, so the check names which it
  is. Overriding the variable *replaces* the current holder's access rather than
  adding to it — coordinate before changing it.
- **`sudo -n lchat` is gated on `lchat-operators`** — SSH can succeed while
  every privileged command fails, so the two are checked separately.

Related, and **not** encoded because it is a `tofu` concern rather than a
credential one: `data.aws_ami` in that file is `most_recent = true` with no
`lifecycle { ignore_changes = [ami] }` on the instance, so a plain `tofu apply`
will **destroy and recreate** the Dublin box once Canonical publishes a newer
image. Always `tofu plan` first and read it.

## Credential state at handoff

- **Canaries — unblocked.** WireGuard up, SSH to both boxes, `lchat-operators`
  membership and the sudo allowlist all verified working.
- **Publishing — one unlock away.** `bw` installed and logged in (EU vault,
  Owner, fingerprint-verified); the signing key is present as a hidden field,
  matching what `release.sh` expects. Vault was locked throughout the session.
- **Dev mesh — blocked on SSH only.** Needs the per-machine `eleven-dev-box`
  private key, which is not on this machine, was never in the operator vault,
  and is not in the Bitwarden migration list — it belongs to whoever provisioned
  the boxes. The Helsinki node additionally needs the 1Password-held key. The
  AWS/DNSimple half of the tofu step is available.

sops is gone from this tool entirely — the vault is no longer used.
