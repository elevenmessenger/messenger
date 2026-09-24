# 🤖 Open join links — a knock, not a key

Status: **designed, not built.**

## Goal

Let a space publish one reusable link (the "join our space" link you'd put in
a newsletter, a Discord bio, or a sign on the wall) that anyone can use to ask
to join. This is familiar from WhatsApp/Signal group links and Discord/Slack
invite links, and today's invites can't do it: every invite is **single-use**
and minted for **one** named person (`docs/invite-redesign.md`,
`claimKeyInvite` in `db.go`).

We have to do it without breaking the one rule: a compromised server gets
nothing.

## Why the link can't carry a key

Today's invite fragment `#<T>` unwraps a bootstrap key that the inviter's
device wrapped for exactly one joiner. It's safe because it's single-use: the
secret stops working once it's claimed.

A *reusable* link that works the same way would have to unwrap the
**instance key** (and default thread keys) for anyone who holds it. Links
leak: people forward them, screenshot them, post them publicly, and paste them
into search boxes. Anyone with a leaked link could decrypt all-members content
(profile photos, "about me" text, the space thread and its app state, member
apps) **without ever appearing on the roster**. They'd only need the ciphertext,
which a compromised server hands over. That is the exact outcome the one rule
exists to prevent.

So **the open link grants the right to ask, never the ability to decrypt.**
Keys only reach a joiner once a device that already holds them wraps them to
that joiner's public key, and that device is a person's or the space's bot.

## Flow

### Mint (admin)

The admin turns on **Open join link** in the Admin app. Their browser mints a
random link id `L` and the server stores the link's policy row:
`join_links(id, created_by, created_at, expires_at, max_joins, joins,
approval, revoked_at)`. The link is `…/join/<space>#l=<L>`. `L` is a plain
lookup handle, not a secret: it can't decrypt anything. It still rides in the
fragment, which keeps it out of referrer headers and server access logs.

### Knock (joiner)

1. The joiner opens the link. The join page shows the space's branding (group
   name, server avatar, description), which is already served to invite-link
   holders (CLAUDE.md § branding), so no new plaintext is exposed.
2. Their browser generates their ECDH keypair, exactly as a normal join does.
3. They enter a display name and an optional note ("I'm Sam from the running
   club"). Both are **user content**, so the browser seals them to each admin's
   public key (the same sealing reports use, `docs/moderation.md`). The server
   stores `join_requests(id, link_id, pubkey, sealed_intro, created_at,
   status)` and rate-limits by IP and by link.
4. The joiner gets a **pending device token** scoped to one thing: polling (or
   a WebSocket subscription on) their own request's status. It can't read
   threads, the roster, or blobs.

### Approve (admin device or bot)

- **Manual (default):** admins see a "Requests to join" queue in the Admin app,
  decrypt the intros, and tap Approve or Decline. On Approve, the admin's
  browser wraps the instance key and the space's default-group thread keys to
  the joiner's public key and POSTs the wrapped blobs. The server marks the
  request approved and upgrades the pending token to a normal device token.
  This is the same shape as adding someone to a thread today.
- **Auto-approve (opt-in):** the space's Eleven sidecar, which is already an
  E2EE member holding the instance key (`docs/bots.md`), watches the queue and
  wraps keys straight away. That gives "anyone can join instantly" with no
  admin online. It's a pure outbound client, so nothing moves into the server
  process.

Declining deletes the request. Banned public keys (`bans`) and blocked IP
bursts are rejected before the request reaches any queue.

### History

A joiner gets the instance key and the keys of the space's default groups.
Thread keys don't rotate today, so a thread key opens that thread's whole
history: anyone let in through the link can read the default groups' past
messages, just as a member added by name can. If spaces want link joiners to
start from a clean slate, that needs per-thread key epochs (rotate on join,
wrap only the new epoch). That's a separate, larger change, listed under open
questions rather than folded into this design.

## What the server learns

| Piece | Server sees |
|---|---|
| The link | That a space has an open link, its policy (expiry, cap, approval mode), and join counts. |
| A request | A public key, a timestamp, the IP (for rate limiting, not stored past the window), and an opaque sealed intro. **Not** the name or note. |
| An approval | That request X became member Y, plus wrapped key blobs it can't open. |

This is the same class of connection metadata the roster already exposes. No
new plaintext, and no usable key.

## Guardrails

- **Off by default.** Only admins can turn it on. It reuses the existing
  invite-pause switch, so pausing invites also pauses the link (and records
  that in the moderation audit log).
- **Revoke and rotate.** Revoking kills `L` at once. Rotating mints a new `L`
  and revokes the old one. Pending requests on a revoked link stay in the queue
  for an admin to decide on, and are never auto-approved.
- **Expiry and cap.** An optional `expires_at` and `max_joins` are both shown
  in the Admin app with pluralised, localised counts ("3 of 50 joins used").
- **Seat cap on paid spaces.** Business is billed per seat
  (`docs/pricing-bands.md`), so an auto-approving open link could quietly run
  up a bill. Auto-approve stops at the space's paid seat count and falls back
  to the manual queue, with an inline notice to admins. It never auto-buys
  seats.
- **Abuse.** Rate-limit knocks per IP and per link. The queue shows invite
  lineage ("joined via open link", `docs/moderation.md`) so reports on link
  joiners are distinguishable from people invited by name.
- **Honesty in the UI.** When auto-approve is on, the Admin app says so plainly:
  anyone who finds the link can read the default groups, history included.
  End-to-end encryption still protects against a compromised server, but it
  can't protect a space from members it let in.

## Native

Per the web-and-native rule, the knock and approve flows land on iOS first,
then Mac. The joiner side is the native add-chat screen (it already renders
branding before any key exists). The approver side is the Admin app's request
queue, and approval wraps keys through `LChatCore`, the same as the web.

## Slices

1. Server: `join_links` + `join_requests` tables (additive), mint/revoke
   endpoints, the scoped pending token, rate limits. Go tests.
2. Web: the join page's knock mode + the Admin app toggle and queue (manual
   approval only).
3. iOS, then Mac parity.
4. Auto-approve in the Go sidecar (`internal/bot/`), including the seat-cap
   fallback. The Node reference `agent/` gets the same behaviour or an explicit
   "not supported" note.

## Open questions

- Should link joiners be able to read history? Today they can (thread keys
  don't rotate). Hiding history needs per-thread key epochs, a separate design.
- Should members (not just admins) be allowed to approve, the way member invites
  already work, or does an open link always go through admins?
- Should declining silently time out the joiner's page, or tell them? A
  "declined" message is kinder, but it confirms the space exists and is
  watching.
- Should a space get one open link or several labelled ones (e.g. "newsletter",
  "conference"), so admins can tell where joiners came from and revoke one
  source without the others?
