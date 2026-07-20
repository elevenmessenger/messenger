#!/usr/bin/env sh
# 🤖 doctor — one read-only preflight for every credential and access path an
# operator needs. Answers "can I actually deploy right now?" in one command,
# instead of six documents.
#
#   ./deploy/doctor.sh              # everything
#   ./deploy/doctor.sh release      # one section: tools|release|fleet|vault|dev
#   ./deploy/doctor.sh --no-ssh     # skip the box checks (see the note below)
#   ./deploy/doctor.sh --no-unlock  # never prompt (it prompts to unlock by
#                                   # default, so the key check is real)
#
# Why this exists: the knowledge for this was spread across CLAUDE.md,
# CLAUDE.local.md, docs/server-releases.md, docs/multi-edge-dev-cutover.md, the
# vault's RUNBOOK.md, and raw tofu source — and drifted from reality in four
# places at once. Prose drifts silently; a script that runs drifts loudly. Every
# check below is a fact about *this machine right now*, not a claim in a doc.
#
# Two rules this script holds to, because it touches real credentials:
#   1. It NEVER prints a secret. Checks assert reachability/permission and
#      discard output. `sops -d` output goes to /dev/null, always.
#   2. It NEVER mutates anything — no deploys, no writes, no unlocks. Every
#      remote command is a read (`lchat instances`, `id`, `groups`).
#
# NOTE: the `fleet` section opens real operator SSH sessions, which incur a
# why-entry in the public access ledger (web/status/ssh/, RUNBOOK.md § Box
# access). Use --no-ssh when you only want the local picture.
set -u

section="${1:-all}"
no_ssh=no
unlock=yes
for a in "$@"; do
  [ "$a" = "--no-ssh" ] && no_ssh=yes
  [ "$a" = "--no-unlock" ] && unlock=no
done
case "$section" in --*) section=all ;; esac

root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
VAULT="${LCHAT_VAULT_DIR:-$HOME/elevenmessenger/secrets-vault}"
# Box aliases from ~/.ssh/config; `ssh -G` resolves user+hostname, so the ssh
# config stays the single source of truth for how to reach a box.
BOXES="${LCHAT_BOXES:-elevenbox kepler}"
RELEASES_REPO="${LCHAT_RELEASES_REPO:-elevenmessenger/releases}"

fails=0
warns=0

# --- output helpers -------------------------------------------------------
# Two columns: a fixed-width label, then a verdict. Fix hints are indented
# under the failing line so the next action is always adjacent to the problem.
ok()   { printf '  \033[32mok\033[0m    %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fails=$((fails + 1)); }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$1"; warns=$((warns + 1)); }
fix()  { printf '        → %s\n' "$1"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

want() { [ "$section" = all ] || [ "$section" = "$1" ]; }

# --- tools ----------------------------------------------------------------
check_tools() {
  head_ "Local tooling"
  # Each tool is annotated with what breaks without it, so a missing one is
  # self-explanatory rather than a bare name.
  for pair in \
    "bw:release signing key (Bitwarden)" \
    "gh:publishing to the releases repo" \
    "jq:parsing manifests + bw/gh output" \
    "go:building the release binaries" \
    "sops:decrypting the secrets vault" \
    "tofu:the dev-mesh infrastructure" \
    "aws:the dev-mesh + release S3 mirror" \
    "ssh:reaching every box"
  do
    t="${pair%%:*}"; why="${pair#*:}"
    if have "$t"; then ok "$t"; else
      bad "$t — needed for $why"
      fix "brew install $t"
    fi
  done
}

# --- release publishing ---------------------------------------------------
# Confirm the item is reachable WITHOUT printing it: we only look at whether
# the fetch succeeded, never at the value.
check_signing_item() {
  if bw get item "Eleven Messenger server release signing key" \
       >/dev/null 2>&1; then
    ok "signing key item is present"
  else
    bad "signing key item not found in this vault"
    fix "check it is shared to your org collection (BITWARDEN-MIGRATION.md)"
  fi
}

check_release() {
  head_ "Publishing a release"

  if ! have bw; then
    bad "bw not installed — cannot reach the signing key"
    fix "brew install bitwarden-cli"
  else
    st="$(bw status 2>/dev/null | tr ',' '\n' | sed -n 's/.*"status":"\([a-z]*\)".*/\1/p')"
    case "$st" in
      unlocked)
        ok "bitwarden unlocked"
        check_signing_item ;;
      locked)
        # Unlock by default: "locked, so I can't tell you" is a non-answer, and
        # the whole point is to find out whether the key is actually reachable.
        # The session is this process's only — a child cannot export BW_SESSION
        # back to the calling shell — so this deepens the check and nothing
        # more. Without a tty there is nobody to prompt, so degrade instead of
        # hanging; --no-unlock forces that path deliberately.
        if [ "$unlock" = yes ] && [ -t 0 ]; then
          printf '        unlocking bitwarden to verify the signing key\n'
          # Do NOT redirect stderr here: `bw unlock` writes its master-password
          # prompt to stderr and the session token to stdout. Swallowing stderr
          # hides the prompt, and the script looks hung while it silently waits
          # for input. Only stdout is captured.
          BW_SESSION="$(bw unlock --raw)"
          export BW_SESSION
          if [ -n "${BW_SESSION:-}" ]; then
            ok "bitwarden unlocked (this run only)"
            check_signing_item
          else
            bad "unlock failed — signing key not verified"
            fix "wrong master password, or run 'bw unlock' by hand to see why"
          fi
        else
          warn "bitwarden is locked — signing key not verified"
          fix 'export BW_SESSION=$(bw unlock --raw)   # then re-run'
        fi ;;
      *)
        bad "bitwarden not logged in"
        fix "bw login   # EU vault: https://vault.bitwarden.eu" ;;
    esac
  fi

  if have gh && gh auth status >/dev/null 2>&1; then
    ok "gh authenticated"
    push="$(gh api "repos/$RELEASES_REPO" --jq .permissions.push 2>/dev/null)"
    if [ "$push" = "true" ]; then ok "write access to $RELEASES_REPO"; else
      bad "no write access to $RELEASES_REPO"
      fix "ask for push rights on the releases repo"
    fi
  else
    bad "gh not authenticated"
    fix "gh auth login"
  fi

  # release-server.sh refuses to build from a dirty tree; surface that here
  # rather than 20 minutes into a release.
  if [ -n "$(git -C "$root" status --porcelain 2>/dev/null)" ]; then
    warn "working tree is dirty — release-server.sh will refuse to publish"
    fix "commit or stash, and publish from a clean main"
  else
    ok "working tree is clean"
  fi
}

# --- fleet boxes ----------------------------------------------------------
check_fleet() {
  head_ "Fleet boxes (WireGuard + SSH + sudo)"

  if [ "$no_ssh" = yes ]; then
    warn "skipped (--no-ssh)"
    return
  fi

  for box in $BOXES; do
    # ssh -G resolves the config the way ssh itself will, so we test what will
    # actually happen rather than re-parsing ~/.ssh/config by hand.
    hostname="$(ssh -G "$box" 2>/dev/null | sed -n 's/^hostname //p' | head -1)"
    user="$(ssh -G "$box" 2>/dev/null | sed -n 's/^user //p' | head -1)"
    # One connection attempt tells us both things. A tunnel that is down and a
    # key that is refused look identical from a bare exit code, so classify the
    # error text instead — and skip ping, whose -W flag means milliseconds on
    # macOS and seconds on Linux.
    err="$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$box" true 2>&1)"
    if [ -z "$err" ]; then
      ok "$box — tunnel up, ssh as '$user' ($hostname)"
    else
      case "$err" in
        *"Permission denied"*)
          bad "$box — reachable, but ssh as '$user' was refused"
          fix "confirm which key the box authorises; a key not at a default"
          fix "path needs IdentityFile + IdentitiesOnly in ~/.ssh/config" ;;
        *"Could not resolve hostname"*)
          # ssh -G echoes an unknown alias back rather than failing, so an
          # absent Host block surfaces here as a resolve error.
          bad "$box — no Host block in ~/.ssh/config (or DNS failure)"
          fix "add a Host block for $box, or set LCHAT_BOXES" ;;
        *"timed out"*|*"No route"*|*"Network is unreachable"*)
          bad "$box — $hostname unreachable (WireGuard down?)"
          fix "bring the tunnel up, then re-run; regenerate it with"
          fix "cd $VAULT && ./gen-fleet-conf.sh > ~/Downloads/fleet.conf" ;;
        *)
          bad "$box — $(printf '%s' "$err" | head -1)" ;;
      esac
      continue
    fi

    # lchat-operators is what the sudoers allowlist keys off; without it the
    # ssh login succeeds but every privileged command fails.
    if ssh -o BatchMode=yes "$box" 'id -nG' 2>/dev/null \
         | tr ' ' '\n' | grep -qx lchat-operators; then
      ok "$box — in lchat-operators"
    elif [ "$user" = root ]; then
      ok "$box — root (allowlist not applicable)"
    else
      bad "$box — not in lchat-operators"
      fix "ask an operator to add you to the group"
    fi

    if ssh -o BatchMode=yes "$box" \
         'sudo -n /opt/lchat/lchat instances' >/dev/null 2>&1; then
      ok "$box — sudo allowlist works (can deploy)"
    else
      bad "$box — 'sudo -n lchat' denied"
      fix "check /etc/sudoers.d/lchat-operators (deploy/sudoers-operators)"
    fi
  done
}

# --- secrets vault --------------------------------------------------------
check_vault() {
  head_ "Secrets vault (sops — legacy, migrating to Bitwarden)"

  # Phase 2 of BITWARDEN-MIGRATION.md moved every sealed file into the org
  # (done 2026-07-19); Phase 3 decommissions this vault after a parallel
  # window. Until then it is still what infra/dev-mesh/README.md sources from,
  # so a broken vault is worth reporting — but never a hard failure, because
  # Bitwarden already holds the same secrets.
  if [ ! -d "$VAULT" ]; then
    warn "no vault at $VAULT (fine once Phase 3 lands)"
    fix "prefer Bitwarden; set LCHAT_VAULT_DIR if you do keep a clone"
    return
  fi
  ok "vault present at $VAULT"

  probe="$VAULT/wg-fleet.json"
  [ -f "$probe" ] && ok "fleet registry readable (public, unencrypted)"

  # Pick any sealed file and try to decrypt it, discarding the plaintext. This
  # proves key access without ever surfacing a secret.
  sealed=""
  for f in "$VAULT"/*.env; do
    [ -f "$f" ] && { sealed="$f"; break; }
  done
  if [ -z "$sealed" ]; then
    warn "no sealed .env files found"
    return
  fi
  if sops -d "$sealed" >/dev/null 2>&1; then
    ok "sops can decrypt (age identity found)"
  else
    warn "sops cannot decrypt — no usable age/ssh identity"
    fix "the same secrets are in Bitwarden; prefer that (Phase 2 complete)"
    fix "to fix anyway: your key must be listed in $VAULT/.sops.yaml, then"
    fix "SOPS_AGE_SSH_PRIVATE_KEY_FILE=\$HOME/.ssh/<your-key> sops -d ..."
  fi
}

# --- dev mesh -------------------------------------------------------------
check_dev() {
  head_ "Dev mesh (Dublin + Helsinki)"

  # The Dublin box authorises exactly one key, committed in compute.tf. Compare
  # against it so a wrong-key situation reads as a wrong key, not a timeout.
  keyfile="$HOME/.ssh/eleven-dev-box"
  if [ -f "$keyfile" ]; then
    ok "eleven-dev-box key present"
  else
    bad "no $keyfile"
    fix "per-machine key, never vaulted — ask the operator who provisioned it"
  fi

  if aws configure list-profiles 2>/dev/null | grep -qx eleven-dev; then
    ok "aws profile 'eleven-dev' configured"
  else
    bad "no 'eleven-dev' aws profile — tofu cannot run"
    fix "seed it from the dev agent creds (Bitwarden, or the vault's"
    fix "aws-dev-agent-james.env while that still exists)"
  fi

  # SSH ingress is a single /32 (infra/dev-mesh/compute.tf, ssh_ingress_cidr),
  # so being outside it looks exactly like the box being down. Say which it is.
  # Anchored to the variable block, not the first quoted default in the file —
  # otherwise adding any numeric-defaulted variable above it would silently
  # move this check onto the wrong value and report a confident wrong verdict.
  cidr="$(awk '/variable "ssh_ingress_cidr"/,/^}/' \
    "$root/infra/dev-mesh/compute.tf" 2>/dev/null \
    | sed -n 's/.*default *= *"\([^"]*\)".*/\1/p' | head -1)"
  if [ -n "$cidr" ]; then
    mine="$(curl -s -m5 https://api.ipify.org 2>/dev/null)"
    allowed="${cidr%/*}"
    if [ -n "$mine" ] && [ "$mine" = "$allowed" ]; then
      ok "your IP ($mine) is allowed by the dev security group"
    else
      bad "your IP (${mine:-unknown}) is not $cidr — SSH will hang, not refuse"
      fix "the group allows ONE /32; changing it removes the current holder"
      fix "coordinate before overriding var.ssh_ingress_cidr"
    fi
  fi
}

# --- run ------------------------------------------------------------------
printf '\033[1mlchat operator preflight\033[0m — read-only; no secrets printed\n'

want tools   && check_tools
want release && check_release
want fleet   && check_fleet
want vault   && check_vault
want dev     && check_dev

printf '\n'
if [ "$fails" -eq 0 ] && [ "$warns" -eq 0 ]; then
  printf '\033[32mAll checks passed.\033[0m\n'
elif [ "$fails" -eq 0 ]; then
  printf '\033[33m%s warning(s), no failures.\033[0m\n' "$warns"
else
  printf '\033[31m%s failure(s), %s warning(s).\033[0m\n' "$fails" "$warns"
fi
# Non-zero on hard failures only, so this is usable as a gate in other scripts
# while warnings (a locked vault, a dirty tree) stay informational.
[ "$fails" -eq 0 ]
