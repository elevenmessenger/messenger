#!/usr/bin/env sh
# 🤖 ops dev — the two-node dev mesh (Dublin + Helsinki; docs/multi-edge.md,
# runbook docs/multi-edge-dev-cutover.md).
#
#   ./deploy/ops dev plan                  # tofu plan, with the AMI-replacement guard
#   ./deploy/ops dev deploy [ie|fi]        # build -> scp -> swap -> restart (both by default)
#   ./deploy/ops dev deploy --stage-only   # stop after scp (pair the swap with env edits)
#   ./deploy/ops dev rebuild --yes         # destroy + recreate the Dublin box (new keys)
#
# What this encodes that prose used to carry:
#   - The dev mesh is NOT a release channel. Nothing here touches the signed
#     feed; deploying is scp + stage + swap, by hand, on purpose (the mesh runs
#     unmerged code the fleet updater must never see).
#   - The verb sorts its own credentials out (the release-server.sh shape):
#     values already in the environment win; otherwise Bitwarden fills the
#     gaps — AWS_* from the per-operator dev agent item (docs/secrets.md
#     § AWS), and DNSIMPLE_* from that item too when it carries them, else
#     from the standalone DNSimple token item the migration split out.
#     Unlocks interactively when the vault is locked; no tty -> instructions,
#     never a hang; values are exported for this process only, never printed.
#   - Dublin is arm64 (t4g), Helsinki amd64 — build both, ship the right one.
#   - The binary is staged BESIDE the live one and swapped in a separate step,
#     so router+cloud restart exactly once, and the previous binary is parked
#     as a .bak for one-command rollback.
#   - Dublin runs router + cloud + control (restart all three); Helsinki runs
#     only the router.
#   - compute.tf's aws_ami is `most_recent = true` with no lifecycle guard: the
#     day Canonical publishes a newer image, a plain `tofu apply` DESTROYS AND
#     RECREATES the Dublin box (its /data dies with it; only the EIP survives).
#     `plan` refuses to look green when that is pending; `rebuild` is the
#     deliberate version of the same event.
#   - The dev security group admits SSH only from the per-operator /32
#     allowlist (compute.tf ssh_ingress_cidr), so being outside it looks
#     exactly like a dead box (`ops doctor dev` names which it is). Adding
#     yourself is a PR + `ops dev apply` (an in-place SG update); removing an
#     entry revokes that operator — only with their say-so.
#   - EC2 injects the SSH keypair ONLY at first boot — which is why `rebuild`
#     exists: swapping the key pair in compute.tf does nothing to a running
#     box, and replacing the box is the honest way to rotate a key you don't
#     hold. Helsinki is hand-provisioned Hetzner and cannot be rebuilt from
#     here (only its scoped S3 IAM user lives in the tofu).
set -eu

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
root="$(CDPATH= cd -- "$here/.." && pwd)"
# The Bitwarden item names + value locations this script reads — a contract,
# not a search (deploy/vault-items.sh).
# shellcheck source=deploy/vault-items.sh
. "$here/vault-items.sh"

# The boxes, as committed in docs/multi-edge-dev-cutover.md. The Dublin key is
# the SHARED box key (comment `eleven-dev-box` — box-named, not personal),
# never vaulted: copies live only on operator machines. ssh falls back to
# ~/.ssh/config if it's absent.
BOX_IE="${LCHAT_DEV_BOX_IE:-ubuntu@54.154.95.205}"
BOX_FI="${LCHAT_DEV_BOX_FI:-root@157.180.123.183}"
KEY_IE="$HOME/.ssh/eleven-dev-box"
AWS_PROFILE="${LCHAT_DEV_AWS_PROFILE:-eleven-dev}"

ssh_ie() { if [ -f "$KEY_IE" ]; then ssh -i "$KEY_IE" -o ConnectTimeout=10 "$@"; else ssh -o ConnectTimeout=10 "$@"; fi; }
scp_ie() { if [ -f "$KEY_IE" ]; then scp -i "$KEY_IE" "$@"; else scp "$@"; fi; }

usage() {
  echo "usage: ops dev plan [tofu args] | ops dev apply [tofu args] |" >&2
  echo "       ops dev deploy [ie|fi] [--stage-only] | ops dev rebuild [--yes]" >&2
  exit 2
}

# plan_guard [tofu args...]: run a plan, show it, and hard-stop when it would
# REPLACE a resource. Shared by `plan` (whose whole job this is) and `apply`
# (so an interactive "yes" can't sleepwalk into the AMI rebuild). Extra args
# pass through, so a targeted apply guards exactly the graph it will touch.
plan_guard() {
  planout="$(mktemp -t lchat-dev-plan.XXXXXX)"
  # -detailed-exitcode: 0 no changes, 2 changes present, 1 error. Changes are
  # fine; what we refuse to shrug at is a pending instance REPLACEMENT.
  # (Captured to a file, not piped through tee — a pipeline would report tee's
  # exit status and silently lose tofu's.)
  rc=0
  run_tofu plan -input=false -detailed-exitcode "$@" >"$planout" 2>&1 || rc=$?
  cat "$planout"
  if [ "$rc" -eq 1 ]; then rm -f "$planout"; exit 1; fi
  if grep -q "must be replaced" "$planout"; then
    rm -f "$planout"
    cat >&2 <<'EOF'

  ██ STOP — this plan REPLACES a resource (see "must be replaced" above).
  If it is aws_instance.ie_node, the cause is usually a newer Canonical AMI
  (compute.tf pins nothing: most_recent = true, no lifecycle ignore_changes).
  A plain apply would DESTROY the Dublin box — its /data dies with it; only
  the EIP (and DNS) survive. Your options:
    - apply just the safe resource:  ops dev apply -target=<addr>
    - make the rebuild deliberate:   ops dev rebuild   (new keys, guided)
    - or add lifecycle { ignore_changes = [ami] } to the instance and re-plan
EOF
    exit 1
  fi
  rm -f "$planout"
}

# --- credentials ----------------------------------------------------------
# Only these five ever leave the Bitwarden item for the environment — an
# allowlist, so a stray line in the item can never export something else.
DEV_CRED_VARS='AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|DNSIMPLE_TOKEN|DNSIMPLE_ACCOUNT'

have_aws_auth() {
  [ -n "${AWS_ACCESS_KEY_ID:-}" ] && return 0
  aws configure list-profiles 2>/dev/null | grep -qx "$AWS_PROFILE"
}

# Run tofu with whichever auth we ended up with. Explicit env credentials win;
# AWS_PROFILE is only set when that profile really exists (setting it to an
# absent profile would itself be the error).
run_tofu() {
  if [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then tofu "$@"; else AWS_PROFILE="$AWS_PROFILE" tofu "$@"; fi
}

# find_item <search> <pinned-name> <hint> — resolve exactly one vault item,
# echoing its name. bw reads a LOCAL CACHE of the vault: an item added,
# removed, or deduplicated in another client is invisible here until
# `bw sync` — so a surprising result (none, or more than one) gets one sync
# and retry before it is believed. Two items SHARING a name is its own error:
# `bw get item <name>` can't disambiguate, so the vault needs a rename/delete.
find_item() {
  search="$1"; pinned="$2"; hint="$3"
  if [ -n "$pinned" ]; then printf '%s\n' "$pinned"; return 0; fi
  synced=no
  while :; do
    names="$(bw list items --search "$search" 2>/dev/null | jq -r '.[].name' || true)"
    n="$(printf '%s\n' "$names" | grep -c . || true)"
    if [ "$n" = 1 ]; then printf '%s\n' "$names"; return 0; fi
    if [ "$synced" = no ]; then
      echo "ops dev: $n items match '$search' — syncing bw's local cache and retrying" >&2
      bw sync >/dev/null 2>&1 || true
      synced=yes
      continue
    fi
    if [ "$n" = 0 ]; then
      echo "ops dev: no item matching '$search' in your vault ($hint)" >&2
    elif [ "$(printf '%s\n' "$names" | sort -u | grep -c .)" -lt "$n" ]; then
      echo "ops dev: DUPLICATE items named alike match '$search' — bw can't fetch by an" >&2
      echo "  ambiguous name; delete or rename one in the vault, then re-run:" >&2
      printf '%s\n' "$names" | sed 's/^/    /' >&2
    else
      echo "ops dev: several items match '$search' — pin one ($hint):" >&2
      printf '%s\n' "$names" | sed 's/^/    /' >&2
    fi
    return 1
  done
}

load_dev_creds() {
  command -v bw >/dev/null 2>&1 || {
    echo "ops dev: bw is not installed, and the credentials aren't in the environment" >&2
    return 1; }
  command -v jq >/dev/null 2>&1 || { echo "ops dev: jq is required" >&2; return 1; }
  st="$(bw status 2>/dev/null | jq -r '.status' 2>/dev/null || true)"
  case "$st" in
    unlocked) ;;
    locked)
      if [ -t 0 ]; then
        echo "ops dev: unlocking bitwarden to read the dev agent creds" >&2
        # Do NOT redirect stderr: `bw unlock` writes its master-password prompt
        # to stderr and the session token to stdout — swallowing stderr hides
        # the prompt and the script looks hung (the doctor lesson). Only
        # stdout is captured, and the token is never displayed.
        BW_SESSION="$(bw unlock --raw)" || true
        [ -n "${BW_SESSION:-}" ] || { echo "ops dev: unlock failed" >&2; return 1; }
        export BW_SESSION
      else
        echo "ops dev: bitwarden is locked and there is no tty to prompt on" >&2
        echo '  export BW_SESSION=$(bw unlock --raw)   # then re-run' >&2
        return 1
      fi ;;
    *)
      echo "ops dev: bw is not logged in (bw login — EU vault: https://vault.bitwarden.eu)" >&2
      return 1 ;;
  esac

  # The dev agent item is the one contract entry that is a naming CONVENTION
  # rather than an exact name — it is per-operator (each has a revocable
  # aws-dev-agent-<name> IAM identity, docs/secrets.md § AWS), so resolve
  # "exactly one item with the contract prefix"; LCHAT_DEV_CREDS_ITEM pins one.
  item="$(find_item "$BW_ITEM_DEV_AGENT_PREFIX" "${LCHAT_DEV_CREDS_ITEM:-}" \
    "each operator gets their own dev agent creds, docs/secrets.md § AWS; LCHAT_DEV_CREDS_ITEM pins one")" \
    || return 1

  # The item is the sealed env file: KEY=VALUE lines in its secure note (or
  # custom fields). Pull only the allowlisted names; never echo a value.
  lines="$(bw get item "$item" 2>/dev/null | jq -r --arg re "^($DEV_CRED_VARS)=" '
      ((.notes // "" | split("\n")) + [.fields[]? | "\(.name)=\(.value)"])[]
      | select(test($re))' || true)"
  if [ -n "$lines" ]; then
    while IFS= read -r line; do
      k="${line%%=*}"
      # Environment always wins — the item only fills gaps. ($k is allowlisted
      # by the select() above, so the eval can't be steered by item content.)
      eval "cur=\${$k:-}"
      # shellcheck disable=SC2163 # the K=V-operand form of export is intended
      [ -n "$cur" ] || export "$line"
    done <<EOF
$lines
EOF
    echo "ops dev: credentials loaded from bitwarden item '$item'" >&2
  else
    echo "ops dev: note: '$item' carried no AWS_*/DNSIMPLE_* lines in its note or fields" >&2
  fi

  # The Bitwarden migration split the DNSimple token out of the sops-era
  # bundle into its own item, so when the agent item didn't carry it, fetch it
  # from there — by the contract's EXACT name and slot (the login password),
  # no searching, no guessing. A failed fetch gets one cache sync + retry (a
  # freshly shared item is invisible to bw's local cache until then), then a
  # crisp contract error. The account id is public (committed in main.tf) —
  # only the token is a secret.
  if [ -z "${DNSIMPLE_TOKEN:-}" ]; then
    ditem="${LCHAT_DNSIMPLE_ITEM:-$BW_ITEM_DNSIMPLE}"
    json="$(bw get item "$ditem" 2>/dev/null || true)"
    if [ -z "$json" ]; then
      echo "ops dev: item '$ditem' not in bw's local cache — syncing and retrying" >&2
      bw sync >/dev/null 2>&1 || true
      json="$(bw get item "$ditem" 2>/dev/null || true)"
    fi
    if [ -z "$json" ]; then
      echo "ops dev: no bitwarden item named exactly '$ditem'" >&2
      echo "  — the vault contract (deploy/vault-items.sh); is it shared to your collection," >&2
      echo "  or was it renamed without a matching PR?" >&2
      return 1
    fi
    tok="$(printf '%s' "$json" | jq -r '.login.password // empty' 2>/dev/null || true)"
    [ -n "$tok" ] || {
      echo "ops dev: the vault contract expects the DNSimple token in the PASSWORD slot" >&2
      echo "  of '$ditem' (deploy/vault-items.sh) — fix the item, or export DNSIMPLE_TOKEN" >&2
      return 1; }
    export DNSIMPLE_TOKEN="$tok"
    echo "ops dev: DNSIMPLE_TOKEN loaded from bitwarden item '$ditem'" >&2
  fi
}

# ensure_creds: make DNSIMPLE_TOKEN + AWS auth real, from env or Bitwarden.
ensure_creds() {
  # The account id is public (176940, committed in main.tf) — default it here
  # rather than in the bw path, so a hand-exported DNSIMPLE_TOKEN (which skips
  # Bitwarden entirely) still gets a working provider config.
  [ -n "${DNSIMPLE_ACCOUNT:-}" ] || export DNSIMPLE_ACCOUNT=176940
  if [ -z "${DNSIMPLE_TOKEN:-}" ] || ! have_aws_auth; then
    load_dev_creds || {
      echo "ops dev: still missing credentials — export DNSIMPLE_TOKEN/DNSIMPLE_ACCOUNT and" >&2
      echo "  AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY (or configure the '$AWS_PROFILE' aws" >&2
      echo "  profile), or make your dev agent item reachable in bw and re-run" >&2
      exit 1
    }
  fi
  [ -n "${DNSIMPLE_TOKEN:-}" ] || {
    echo "ops dev: DNSIMPLE_TOKEN still unset (the item didn't carry it?)" >&2; exit 1; }
  have_aws_auth || {
    echo "ops dev: no AWS credentials (env or '$AWS_PROFILE' profile)" >&2; exit 1; }
}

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
  ensure_creds
  [ -d .terraform ] || run_tofu init -input=false
  plan_guard "$@"
  ;;

apply)
  # The self-serve apply: same credential fetch, same replacement guard —
  # tofu's own interactive approve remains the final gate. Extra args pass
  # through (e.g. `ops dev apply -target=aws_security_group.ie_node` to land
  # a security-group change while an AMI replacement is pending).
  cd "$root/infra/dev-mesh"
  ensure_creds
  [ -d .terraform ] || run_tofu init -input=false
  plan_guard "$@"
  run_tofu apply "$@"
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
  cd "$root"   # build-linux.sh compiles the package at the current directory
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
    # /32 allowlist, not that the box is down: run `ops doctor dev`.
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

rebuild)
  # Destroy + recreate the Dublin box — the deliberate key rotation. EC2
  # injects the keypair only at first boot, so this is how you take over a box
  # whose key you don't hold: commit YOUR public key + /32 to compute.tf,
  # replace the instance, and it boots trusting only you. The EIP, S3 bucket
  # (hibernated spaces, mesh membership, the id ledger), IAM, and the Route53
  # zone are separate resources and survive; the box's /data does not.
  confirm=no
  for a in "$@"; do case "$a" in --yes) confirm=yes ;; *) usage ;; esac; done
  ct="$root/infra/dev-mesh/compute.tf"

  # A fresh box trusts exactly one key — make sure it will be one you hold.
  # Generating is safe (refuses to overwrite); committing it is the PR's job.
  if [ ! -f "$KEY_IE" ]; then
    echo "ops dev: no $KEY_IE — generating a fresh box key (never vaulted; the"
    echo "  rebuilt box trusts it alone, so share it with the other operators)"
    ssh-keygen -q -t ed25519 -N '' -C eleven-dev-box -f "$KEY_IE"
  fi
  mypub="$(ssh-keygen -y -f "$KEY_IE" | awk '{print $1" "$2}')"
  tfpub="$(awk '/resource "aws_key_pair" "ie_node"/,/^}/' "$ct" \
    | sed -n 's/.*public_key *= *"\([^"]*\)".*/\1/p' | awk '{print $1" "$2}')"
  if [ "$mypub" != "$tfpub" ]; then
    echo "ops dev: compute.tf's key pair is NOT your key — tofu applies what the file says," >&2
    echo "  so the rebuilt box would trust someone else. Put your public key in" >&2
    echo "  aws_key_pair.ie_node (a reviewed PR — the public key is committed on purpose):" >&2
    echo "    public_key = \"$(ssh-keygen -y -f "$KEY_IE")\"" >&2
    exit 1
  fi

  # Same rule for the SSH allowlist: outside it, the post-rebuild SSH wait
  # would hang forever and read as a dead box. TF_VAR_ssh_ingress_cidr (a
  # JSON list) overrides the committed default, same as for tofu itself;
  # either way, every a.b.c.d/nn token counts.
  cidrs="$(printf '%s' "${TF_VAR_ssh_ingress_cidr:-}" \
    | grep -oE '[0-9]+(\.[0-9]+){3}/[0-9]+' || true)"
  [ -n "$cidrs" ] || cidrs="$(awk '/variable "ssh_ingress_cidr"/,/^}/' "$ct" \
    | grep -oE '[0-9]+(\.[0-9]+){3}/[0-9]+' || true)"
  mine="$(curl -s -m5 https://api.ipify.org 2>/dev/null || true)"
  if [ -z "$mine" ] || ! printf '%s\n' "$cidrs" | sed 's|/.*||' | grep -qxF "$mine"; then
    echo "ops dev: the security group would admit [$(printf '%s' "$cidrs" | tr '\n' ' ')] but your IP" >&2
    echo "  is ${mine:-unknown} — the rebuilt box would be unreachable from here. Add your /32" >&2
    echo "  to ssh_ingress_cidr in compute.tf (removing an entry revokes that operator)." >&2
    exit 1
  fi

  if [ "$confirm" != yes ]; then
    cat <<EOF
ops dev rebuild — this DESTROYS and recreates the Dublin box.
  dies:     everything on its disk — /data (non-hibernating dev spaces, the
            router registry, router/cloud/home env files and their tokens)
  survives: the EIP (DNS keeps pointing right), the S3 bucket (hibernated
            spaces, mesh membership, the id ledger), IAM, the Route53 zone
  needs:    LCHAT_MESH_TOKEN re-paired with Helsinki afterwards, and the env
            files rebuilt (the runbook's Step 3 blocks)
Coordinate first — this tears down the live half of the dev mesh until
re-provisioned. Re-run with --yes to proceed (tofu will still show its plan
and ask for approval).
EOF
    exit 1
  fi

  cd "$root/infra/dev-mesh"
  ensure_creds
  [ -d .terraform ] || run_tofu init -input=false
  # tofu's own interactive approve is the second gate — read the plan: it
  # should replace aws_instance.ie_node (and the key pair), nothing else
  # destructive.
  run_tofu apply -replace=aws_instance.ie_node

  ip="$(run_tofu output -raw ie_node_ip)"
  bucket="$(run_tofu output -raw mesh_bucket)"
  # Same EIP, new host key — the stale known_hosts entry would make every ssh
  # fail with "REMOTE HOST IDENTIFICATION HAS CHANGED", so drop it first.
  ssh-keygen -R "$ip" >/dev/null 2>&1 || true
  echo "ops dev: waiting for the new box to accept ssh ($ip)"
  i=0
  until ssh -i "$KEY_IE" -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        "ubuntu@$ip" true 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 60 ] || { echo "ops dev: box not reachable after 5m — check the AWS console" >&2; exit 1; }
    sleep 5
  done

  # First provision: fresh arm64 binary + `lchat bootstrap` (writes the
  # router/control/cloud units and starts the router). After this, routine
  # updates go through `ops dev deploy ie`.
  ver="$(git -C "$root" rev-parse --short HEAD)"
  tmp="$(mktemp -d -t lchat-rebuild.XXXXXX)"
  trap 'rm -rf "$tmp"' EXIT
  cd "$root"   # we were in infra/dev-mesh; build-linux.sh compiles the cwd package
  echo "ops dev: building $ver for linux/arm64 and bootstrapping"
  OUT="$tmp/lchat" ARCH=arm64 "$here/build-linux.sh" "$ver"
  scp_ie -q "$tmp/lchat" "ubuntu@$ip:/tmp/lchat"
  ssh_ie "ubuntu@$ip" 'sudo mkdir -p /opt/lchat && sudo mv /tmp/lchat /opt/lchat/lchat \
    && sudo chmod +x /opt/lchat/lchat && sudo /opt/lchat/lchat bootstrap'

  # The env files are derived facts plus one secret — encoded here so no
  # runbook is needed. The mesh token is READ from the surviving Helsinki box
  # (the pair must match) and never printed; the cloud admin token is freshly
  # minted, because a rebuild is a new cloud.
  echo "ops dev: writing /data/router.env + /data/cloud.env"
  mesh_token="$(ssh -o ConnectTimeout=10 "$BOX_FI" \
    "sudo grep '^LCHAT_MESH_TOKEN=' /data/router.env | cut -d= -f2-" 2>/dev/null || true)"
  [ -n "$mesh_token" ] || echo "ops dev: WARNING: couldn't read Helsinki's mesh token —" \
    "router.env is written without LCHAT_MESH_TOKEN; the mesh stays unpaired until it is set on both boxes" >&2
  admin_token="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  {
    printf 'LCHAT_MESH_DOMAINS=dev.11ch.at\n'
    printf 'LCHAT_DNS_PROVIDER=route53\n'
    printf 'LCHAT_WILDCARD_DOMAINS=dev.11ch.at\n'
    printf 'AWS_REGION=eu-west-1\n'
    printf 'LCHAT_HIBERNATE_BUCKET=%s\n' "$bucket"
    printf 'LCHAT_MESH_REGION=ie\n'
    printf 'LCHAT_MESH_SELF=https://one.ie.dev.11ch.at\n'
    [ -z "$mesh_token" ] || printf 'LCHAT_MESH_TOKEN=%s\n' "$mesh_token"
  } | ssh_ie "ubuntu@$ip" 'sudo tee /data/router.env >/dev/null && sudo chmod 600 /data/router.env'
  {
    printf 'LCHAT_CLOUD_BASE_DOMAIN=dev.11ch.at\n'
    printf 'LCHAT_CLOUD_ID_LEDGER=1\n'
    printf 'LCHAT_HIBERNATE_BUCKET=%s\n' "$bucket"
    printf 'LCHAT_HIBERNATE_REGION=eu-west-1\n'
    printf 'LCHAT_CLOUD_REGION=ie\n'
    printf 'LCHAT_ADMIN_TOKEN=%s\n' "$admin_token"
  } | ssh_ie "ubuntu@$ip" 'sudo tee /data/cloud.env >/dev/null && sudo chmod 600 /data/cloud.env'
  ssh_ie "ubuntu@$ip" 'sudo systemctl restart lchat-router lchat-cloud lchat-control'

  # A fresh registry knows no routes: the surviving peer bulk-seeds every
  # in-scope route into it (meshreplicate.go — mesh-seed exists exactly for a
  # freshly joined box). sudo strips env, so the peer's mesh config is
  # sourced explicitly (the old runbook's hardest-won gotcha).
  if [ -n "$mesh_token" ]; then
    echo "ops dev: seeding routes from Helsinki"
    ssh -o ConnectTimeout=10 "$BOX_FI" \
      "sudo sh -c 'set -a; . /data/router.env; set +a; /opt/lchat/lchat mesh-seed https://one.ie.dev.11ch.at'" \
      || echo "ops dev: WARNING: mesh-seed failed — rerun it on Helsinki when the router is up" >&2
  fi

  cat <<EOF

Dublin rebuilt on $ip (same EIP — DNS untouched), running $ver, trusting only
your key: env files written, units restarted, routes seeded from Helsinki.
Not yet encoded in this verb — EXTEND IT here when next needed, don't reach
for a runbook: the dev home server (/data/home.env + its unit) and the
cloud.env demo/pool extras.
  verify: ssh ubuntu@$ip journalctl -u lchat-router -n 40 --no-pager | grep -i wildcard
  then:   land the compute.tf PR if it changed for this rebuild, and
          ./deploy/ops ledger "rebuilt the dev-mesh Dublin box"
EOF
  ;;

*) usage ;;
esac
