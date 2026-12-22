# 🤖 The Bitwarden vault contract — the ONE place the scripts and the vault
# agree on item names and where each value lives. Scripts read exactly what
# this file says and fail crisply when the vault doesn't match; they never
# guess. The vault side keeps these items named exactly this way — renaming
# one is a reviewed PR here plus the vault edit, in step, never one without
# the other (the sudoers-operators rule, applied to the vault).
#
# Sourced by release-server.sh, doctor.sh, ops-dev.sh, ops-homepush.sh. POSIX sh; constants
# only — no logic, no side effects, nothing here is secret (names, not
# values).
# shellcheck disable=SC2034  # consumed by the sourcing scripts

# The Ed25519 seed that signs the server release feed. VALUE: a hidden custom
# field — the item has no password slot, and the field carries no agreed name
# yet, so readers pick the only >40-char field value. Naming that field (e.g.
# `credential`) and reading it exactly is the remaining half of this
# contract; doing so is a coordinated vault edit + script change.
BW_ITEM_SIGNING_KEY="Eleven Messenger server release signing key"

# The DNSimple API token (Eleven account 176940) — the tofu dnsimple provider
# and DNS-01 issuance. VALUE: the login PASSWORD slot, nothing else.
BW_ITEM_DNSIMPLE="lchat DNSimple DNS-01 token (11ch.at — Eleven Messenger acct 176940)"

# The App Store Connect API key — TestFlight uploads, notarization, and the
# ASC REST scripts (`ops native`, ios/release-*.sh). VALUE: the .p8 PEM in
# the item's NOTES; custom fields `key_id` and `issuer_id` (not secrets, but
# they only mean anything beside the key, so they live with it). The key
# needs the Admin role (ios/release-ios.sh header).
BW_ITEM_ASC_KEY="Eleven Messenger App Store Connect API key"

# The Sparkle EdDSA private key that signs Mac updates (`ops native`,
# ios/release-mac.sh). VALUE: the base64 line `generate_keys -x` exports, in
# the login PASSWORD slot.
BW_ITEM_SPARKLE_KEY="Eleven Messenger Sparkle EdDSA key"

# Per-operator dev agent credentials (docs/secrets.md § AWS): every operator
# holds EXACTLY ONE item whose name starts with this prefix — theirs, named
# for their revocable IAM identity (aws-dev-agent-<name>). VALUE: the sealed
# env file — KEY=VALUE lines in the secure note (or custom fields).
BW_ITEM_DEV_AGENT_PREFIX="aws-dev-agent-"

# 🤖 The ops env-file notes (collection "Ops env files"): one secure note per
# box env file, named EXACTLY "<name>.env". VALUE: the note's NOTES are the
# whole dotenv file — the complete, current copy of /data/<name>.env.
# Operators can't read the box copy (0600 lchat), and lchat-env-install
# REPLACES the file, so every env change edits the note FIRST and the box is
# installed from it. Two notes sharing a name is an error, never a guess (an
# ambiguous fetch once installed a 0-byte cloud.env, 2026-07-19).
# Read by `ops homepush` (ops-homepush.sh) and checked by `ops doctor`.
#   home.env — the home server's env; homepush adds LCHAT_PUSH_RELAY_URL/_TOKEN
#              and LCHAT_HOME_VAPID_PUBLIC_KEY/_PRIVATE_KEY lines to it.
#   push.env — the push relay's env; its LCHAT_ADMIN_TOKEN line is the relay
#              admin token that mints per-caller relay tokens.
BW_ITEM_HOME_ENV="home.env"
BW_ITEM_PUSH_ENV="push.env"
#   connect.env / fetch.env — the connect broker's and the fetch service's
#              envs, read by `ops carloku service env` when each moves to its
#              Carloku app (names only ever printed).
BW_ITEM_CONNECT_ENV="connect.env"
BW_ITEM_FETCH_ENV="fetch.env"
#   cloud.env — the cloud provisioner's env; `ops cloud carloku configure`
#              adds its LCHAT_CARLOKU_TOKEN line (docs/cloud-on-carloku.md).
BW_ITEM_CLOUD_ENV="cloud.env"
#   🤖 home-support.key — the operator's support-lookup key (ops
#              homesupport; home/supportlookup.go). The note's NOTES are the
#              key alone. Home's env (home.env) carries only its SHA-256.
BW_ITEM_HOME_SUPPORT_KEY="home-support.key"
#   admin.env — the operators' site's env (docs/admin.md), written by `ops
#              admin setup`. Holds the operators' names and addresses, the
#              token that reads cloud's report, and the key that asks home to
#              send an invitation.
BW_ITEM_ADMIN_ENV="admin.env"
#   🤖 admin-link.key — what operator links are signed with (ops admin link).
#              The note's NOTES are the key alone. It goes to no server: the
#              admin holds only the public half, so nothing there can let a
#              new person in.
BW_ITEM_ADMIN_LINK_KEY="admin-link.key"
