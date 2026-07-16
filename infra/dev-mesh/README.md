# 🤖 infra/dev-mesh — the AWS half of the two-node dev mesh

The Dublin (`ie`) node of the relaxed, cut-off staging fleet. Design + the
prod per-country model it rehearses: `docs/dev-mesh.md`. Its own tofu state
(`dev-mesh/terraform.tfstate`) so it tears down independently of the `#550`
activator box in `infra/dev`.

Manages the static skeleton only: the EC2 box + EIP, its security group, the
instance role, the shared `eleven-dev-mesh-*` S3 bucket, the Helsinki node's
scoped IAM user, and the two `*.<cc>.dev.11ch.at` wildcards. The Helsinki
(`fi`) node itself is Hetzner, hand-provisioned like prod's Hetzner boxes.

```sh
cd infra/dev-mesh
# DNSimple lives in the Eleven account (176940) — token from the vault:
set -a; . <(cd ~/elevenmessenger/secrets-vault && sops -d aws-dev-agent-james.env | grep '^DNSIMPLE_'); set +a
AWS_PROFILE=eleven-dev tofu init
AWS_PROFILE=eleven-dev tofu apply
```

The Helsinki node's scoped S3 secret is a sensitive output — seal it into the
vault, never commit it:

```sh
AWS_PROFILE=eleven-dev tofu output -raw fi_node_secret_key   # → vault, in your terminal
```
