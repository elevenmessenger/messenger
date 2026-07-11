# 🤖 Importing a Slack workspace

`eleven import slack` migrates a Slack workspace export into a **fresh** Eleven
space: every Slack user becomes a real member with their own history, channels
become group chats, and each person gets a one-time sign-in link that hands
them their account — messages, reactions, files and all.

```sh
# straight from Slack's API — just a token:
eleven import slack \
  --url https://yourspace.11ch.at \
  --admin-token <token> \
  --slack-token xoxp-…

# or from an admin-downloaded export ZIP:
eleven import slack export.zip \
  --url https://yourspace.11ch.at \
  --admin-token <token> \
  --slack-token xoxp-…        # optional here: only needed to fetch file bytes
```

Run `--dry-run` first: it fetches/parses and prints the plan (people,
channels, message counts, what won't be imported) without importing anything.

## API mode

With no ZIP argument, the importer mirrors the workspace through Slack's Web
API into `--snapshot` (default `./slack-snapshot`) — users, public channels
(archived included), full history, thread replies — in the exact layout of an
admin export, then imports from that. The snapshot is the fetch's resume
state: Slack rate-limits history reads hard on big workspaces, so an
interrupted fetch re-runs only unfinished channels, and the finished snapshot
is a plain-JSON artifact you can inspect (or re-import) offline.

The token needs the user scopes `users:read`, `channels:read`,
`channels:history` — plus `files:read` to bring file bytes across. The fast
way to get one: `eleven import slack --manifest` prints an app manifest —
paste it at api.slack.com/apps → "From a manifest", install to the workspace,
copy the `xoxp-…` User OAuth Token. The app it creates is read-only-shaped:
those four scopes, no bot, no events, nothing it can post with. API mode reads **public
channels only**, same policy as exports: the token could read your DMs and
private channels; the importer never asks for them.

## How it works: ghost members

The server only ever stores ciphertext, so no import can happen server-side —
the migrator runs the ordinary E2EE client, many times over:

1. **One member per Slack user.** For each person, the importer mints a member
   invite (the admin API creates the user row at mint time) and **redeems it
   itself** — generating the keypair, claiming a device token, and publishing
   the person's Slack display name (encrypted under the instance key, which
   the first ghost bootstraps on the fresh space).
2. **Channels → group chats.** Each channel's thread key is generated locally
   and wrapped to every member ghost's public key.
3. **History, backfilled truthfully.** Messages post chronologically, each
   from its true author's session, via the doubly-gated
   `POST /api/import/messages` (author's token + admin bearer) with the
   original timestamp as `created_at` — so dates render correctly on every
   platform and chats sort by their real last activity. Payloads carry the
   original name, a `ts` in ms, and an `imported: {source: "slack", ts}`
   provenance marker. Reactions post as ordinary encrypted reaction events
   from each reactor's ghost; thread replies target their Slack thread root
   via `replyTo`. Backfill sends no pushes and no live broadcasts.
4. **Files** are downloaded from Slack (with `--slack-token`), encrypted under
   the thread key client-side, and uploaded like any attachment. External
   files (Drive links), tombstones, fetch failures, and >50 MB files become
   visible text notes — nothing silently vanishes.
5. **Handover.** For each person the importer mints a one-time **add-device
   claim link** (expiring — see below) and then **signs out** its own session
   for that ghost. Opening the link adopts the keypair: same identity, same
   history, `Mine` styling and all.

## Trust model — read this before running one

- **The importer temporarily holds every ghost's private key.** That is not a
  new exposure — whoever downloaded the Slack export already holds all of its
  plaintext — but it is a real one: the machine running the import is trusted
  by construction. Keys live in the importer's memory; the resume journal
  seals session secrets under a key derived from the admin token (supplied
  per run, never stored).
- **A claim link IS the account.** Send each person their link individually,
  over the most private channel you have. Never paste the table into the old
  Slack, a shared doc, or a group email. Claims are one-time: if someone's
  link says "already used" and they never used it, treat the account as
  compromised and tell the admin.
- **Links expire** (default 14 days, `--expire-days`). An expired, unclaimed
  link stops being a live credential; the person can still join fresh with a
  normal invite — only the *ownership* of their imported history lapses. Their
  messages stay readable by everyone (thread keys are wrapped per member).
- **Never remove an unclaimed ghost from the roster.** Removing a member
  deletes their messages — that's the product's removal semantics, and for an
  imported archive it means punching holes in history. Unclaimed ghosts are
  harmless; leave them.
- **Imported history is admin-attested, not cryptographically authored.** The
  DB authorship is real (each message's author is that person's user id), but
  the sessions that posted it were driven by the importer. The `imported`
  payload marker keeps that honest.
- **Private conversations are never imported.** Standard exports contain
  public channels only. If a compliance-tier export includes `dms.json` /
  `groups.json` / `mpims.json`, the importer reports and skips them: in Slack
  the admin couldn't read those; migrating must not change that.

## Identity policies

- **Names** follow Slack's fallback chain (display name → real name →
  handle), using the per-message profile snapshot when the export carries one.
  Two people with the same name get their handle as a suffix.
- **Deactivated users** get ghosts (their history needs its author) but no
  claim link.
- **Slack apps/bots** fold into one unclaimable "Slack apps" member;
  **unknown authors** (Slack Connect) into "External (Slack)". Each message
  still shows its original name from the payload.
- **The operator** claims their own link like everyone else. The setup-admin
  account stays what it is — an admin credential; grant your claimed account
  the admin role afterwards if you want one daily identity.

## Interruptions and resume

Big imports run for a while (files are bound by Slack's download throttling).
Every mint, thread, upload, and post is journaled in
`<export>.eleven-import.db` beside the ZIP — if the run dies, run the same
command again and it continues exactly where it stopped. The server cannot
dedupe re-encrypted blobs, so the journal is what makes retries safe. A
completed journal refuses to run twice; a resume against a different space or
admin token fails loudly.

## What doesn't come across (v1)

DMs and private channels (above); custom emoji reactions (counted and
reported, not posted as `:shortcodes:`); pins, canvases, huddles, and channel
topic history; join/leave noise. Edits arrive as their final text (flagged in
the payload); a claimed member can delete their imported messages but not
edit them (the edit window has long passed).
