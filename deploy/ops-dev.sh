#!/usr/bin/env sh
# 🤖 ops dev — the two-node dev mesh (Dublin + Helsinki; docs/multi-edge.md,
# runbook docs/multi-edge-dev-cutover.md).
#
#   ./deploy/ops dev plan                  # tofu plan, with the AMI-replacement guard
#   ./deploy/ops dev deploy [ie|fi]        # build -> scp -> swap -> restart (both by default)
#   ./deploy/ops dev deploy --stage-only   # stop after scp (pair the swap with env edits)
#
# What this encodes that prose used to carry:
#   - The dev mesh is NOT a release channel. Nothing here touches the signed
#     feed; deploying is scp + stage + swap, by hand, on purpose (the mesh runs
#     unmerged code the fleet updater must never see).
#   - Dublin is arm64 (t4g), Helsinki amd64 — build both, ship the right one.
#   - The binary is staged BESIDE the live one and swapped in a separate step,
#     so router+cloud restart exactly once, and the previous binary is parked
#     as a .bak for one-command rollback.
#   - Dublin runs router + cloud + control (restart all three); Helsinki runs
#     only the router.
#   - compute.tf's aws_ami is `most_recent = true` with no lifecycle guard: the
#     day Canonical publishes a newer image, a plain `tofu apply` DESTROYS AND
#     RECREATES the Dublin box (its /data dies with it; only the EIP survives).
#     `plan` refuses to look green when that is pending.
#   - The dev security group admits SSH from a single /32, so being outside it
#     looks exactly like a dead box (`ops doctor dev` names which it is).
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"

# The boxes, as committed in docs/multi-edge-dev-cutover.md. The Dublin key is
# per-machine and never vaulted; ssh falls back to ~/.ssh/config if it's absent.
BOX_IE="${LCHAT_DEV_BOX_IE:-ubuntu@54.154.95.205}"
BOX_FI="${LCHAT_DEV_BOX_FI:-root@157.180.123.183}"
KEY_IE="$HOME/.ssh/eleven-dev-box"
AWS_PROFILE="${LCHAT_DEV_AWS_PROFILE:-eleven-dev}"

ssh_ie() { if [ -f "$KEY_IE" ]; then ssh -i "$KEY_IE" -o ConnectTimeout=10 "$@"; else ssh -o ConnectTimeout=10 "$@"; fi; }
scp_ie() { if [ -f "$KEY_IE" ]; then scp -i "$KEY_IE" "$@"; else scp "$@"; fi; }

usage() { echo "usage: ops dev plan | ops dev deploy [ie|fi] [--stage-only]" >&2; exit 2; }

# swap <ie|fi> <ver>: back up the live binary, move the staged one in, restart
# the units that box runs, and confirm the running stamp matches the build.
swap_box() {
  which_box="$1"; ver="$2"
  if [ "$which_box" = ie ]; then box="$BOX_IE"; units="lchat-router lchat-cloud lchat-control"; run() { ssh_ie "$box" "$@"; }
  else box="$BOX_FI"; units="lchat-router"; run() { ssh -o ConnectTimeout=10 "$box" "$@"; }
  fi
  run "sudo cp /opt/lchat/lchat /opt/lchat/lchat.bak-pre-$ver \
       && sudo mv /opt/lchat/incoming/lchat-new /opt/lchat/lchat \
       && sudo chmod +x /opt/lchat/lchat \
       && sudo systemctl restart $units"
  running="$(run '/opt/lchat/lchat version' 2>/dev/null || true)"
  if [ "$running" = "$ver" ] && run 'systemctl is-active --quiet lchat-router'; then
    echo "  $which_box: running $running"
  else
    echo "ops dev: $which_box is NOT healthy after the swap (version '$running', wanted '$ver')" >&2
    echo "  inspect:  ssh $box journalctl -u lchat-router -n 60 --no-pager" >&2
    echo "  rollback: ssh $box 'sudo mv /opt/lchat/lchat.bak-pre-$ver /opt/lchat/lchat && sudo systemctl restart $units'" >&2
    exit 1
  fi
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in

plan)
  cd "$root/infra/dev-mesh"
  # The dnsimple provider (the `dev` NS delegation lives in the prod DNSimple
  # zone) needs its token even for a refresh — from the dev agent creds in
  # Bitwarden, never from a box or a committed file.
  if [ -z "${DNSIMPLE_TOKEN:-}" ]; then
    echo "ops dev: DNSIMPLE_TOKEN is not set — tofu's dnsimple provider will fail." >&2
    echo "  export DNSIMPLE_TOKEN + DNSIMPLE_ACCOUNT from the dev agent creds in Bitwarden" >&2
    exit 1
  fi
  aws configure list-profiles 2>/dev/null | grep -qx "$AWS_PROFILE" || {
    echo "ops dev: no '$AWS_PROFILE' aws profile — seed it from Bitwarden (ops doctor dev)" >&2; exit 1; }
  [ -d .terraform ] || AWS_PROFILE="$AWS_PROFILE" tofu init -input=false

  planout="$(mktemp -t lchat-dev-plan.XXXXXX)"
  trap 'rm -f "$planout"' EXIT
  # -detailed-exitcode: 0 no changes, 2 changes present, 1 error. Changes are
  # fine; what we refuse to shrug at is a pending instance REPLACEMENT.
  # (Captured to a file, not piped through tee — a pipeline would report tee's
  # exit status and silently lose tofu's.)
  rc=0
  AWS_PROFILE="$AWS_PROFILE" tofu plan -input=false -detailed-exitcode >"$planout" 2>&1 || rc=$?
  cat "$planout"
  [ "$rc" -eq 1 ] && exit 1
  if grep -q "must be replaced" "$planout"; then
    cat >&2 <<'EOF'

  ██ STOP — this plan REPLACES a resource (see "must be replaced" above).
  If it is aws_instance.ie_node, the cause is usually a newer Canonical AMI
  (compute.tf pins nothing: most_recent = true, no lifecycle ignore_changes).
  A plain `tofu apply` will DESTROY the Dublin box — its /data dies with it;
  only the EIP (and DNS) survive. Either add
      lifecycle { ignore_changes = [ami] }
  to the instance and re-plan, or accept the rebuild deliberately (back up
  /data first, and expect to re-run the box setup from the cutover runbook).
EOF
    exit 1
  fi
  ;;

deploy)
  targets="ie fi"; stage_only=no
  for a in "$@"; do
    case "$a" in
      ie|fi) targets="$a" ;;
      --stage-only) stage_only=yes ;;
      *) usage ;;
    esac
  done

  ver="$(git -C "$root" rev-parse --short HEAD)"
  if ! git -C "$root" diff --quiet || ! git -C "$root" diff --cached --quiet; then
    ver="${ver}-dirty"
    echo "ops dev: working tree has uncommitted changes — building anyway ($ver)" >&2
  fi

  tmp="$(mktemp -d -t lchat-dev.XXXXXX)"
  trap 'rm -rf "$tmp"' EXIT
  for t in $targets; do
    case "$t" in
      ie) arch=arm64 ;;   # Dublin is a Graviton box
      fi) arch=amd64 ;;
    esac
    echo "ops dev: building $ver for linux/$arch ($t)"
    OUT="$tmp/lchat-$t" ARCH="$arch" "$here/build-linux.sh" "$ver"
  done

  for t in $targets; do
    if [ "$t" = ie ]; then box="$BOX_IE"; else box="$BOX_FI"; fi
    echo "ops dev: staging on $t ($box)"
    # Stage beside the live binary, never over it — the swap is its own step.
    # An SSH hang here usually means you are outside the security group's
    # single /32, not that the box is down: run `ops doctor dev`.
    if [ "$t" = ie ]; then
      ssh_ie "$box" 'sudo mkdir -p /opt/lchat/incoming'
      scp_ie -q "$tmp/lchat-$t" "$box:/opt/lchat/incoming/lchat-new"
    else
      ssh -o ConnectTimeout=10 "$box" 'sudo mkdir -p /opt/lchat/incoming'
      scp -q "$tmp/lchat-$t" "$box:/opt/lchat/incoming/lchat-new"
    fi
  done

  if [ "$stage_only" = yes ]; then
    echo "ops dev: staged at /opt/lchat/incoming/lchat-new on: $targets (not swapped)"
    echo "  swap by hand when ready (pairs with env edits — see the cutover runbook)"
    exit 0
  fi

  for t in $targets; do
    echo "ops dev: swapping + restarting $t"
    swap_box "$t" "$ver"
  done
  echo
  echo "note: this opened dev-box SSH sessions — if this session hasn't written its"
  echo "      access-ledger why-entry yet: ./deploy/ops ledger \"...\""
  ;;

*) usage ;;
esac
