# 🤖 Open join links — a knock, not a key

Status: **built** — slices 1, 2 and 4 on the web (server API in `internal/messenger/joinlinks.go` and `internal/messenger/joinauto.go`; the knock page; the Admin app's links, queue, recent joins and the "anyone with the link" choice), and slice 3 natively (`LChatCore/JoinKnock.swift`; iOS and Mac add-from-link sheets). Still open: a pending request riding the member's Eleven account.

## Goal

Let a space publish one reusable link (the "join our space" link you'd put in
a newsletter, a Discord bio, or a sign on the wall) that anyone can use to ask
to join. This is familiar from WhatsApp/Signal group links and Discord/Slack
invite links, and today's invites can't do it: every invite is **single-use**
and minted for **one** named person (`docs/invite-redesign.md`,
`claimKeyInvite` in `internal/messenger/db.go`).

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

The admin creates an **open join link** in the Admin app and gives it a label
("newsletter", "conference"). A space can have several, so admins can see where
joiners came from and revoke one source without touching the others. The
server mints a random link id `L` and stores the link's policy row:
`join_links(id, label, created_by, created_at, expires_at, max_joins, joins,
approval, paused, revoked_at)`. The link is `…/ask#l=<L>`. `L` is a
plain lookup handle, not a secret: it can't decrypt anything. It still rides in
the fragment, which keeps it out of referrer headers and server access logs.
When the space's branding is sealed, the fragment also carries the branding key
(`#l=<L>~<B>`), the same as on a single-use invite, so the join card can decrypt
the name and description.

The page is the join page (`join.js`), served at `/ask` rather than under
`/join/`. The native apps claim `/join/*` as universal links, and they can't
knock yet, so an open link opened on a phone with the app installed would land
in an app that can't use it. Slice 3 adds `/ask` to the app links once the apps
can knock.

The label is admin-set and shown only to admins, so it's plaintext in the same
narrow way the group name is. It must never carry a joiner's details.

### Knock (joiner)

🤖 Signed off as a mock 2026-11-09 (onboarding-review site, `/join-links/flow.html`):
a join link reuses onboarding flow 2's door and its one shared "How should
<space> see you?" screen, so asking to join feels the same as being invited.

1. The joiner opens the link. The join page shows the space's branding (group
   name, server avatar, description), which is already served to invite-link
   holders (AGENTS.md § branding), so no new plaintext is exposed.
2. Sign-in first: the page hands them to home (`goSignInFirst`, kind `knock`),
   asking for the name step with a note (`&jp=1&jq=1`,
   docs/onboarding-and-home-server.md § Sign-in-first invites, contract v3).
   Every door ends on that step — signed in, or continuing without an account.
   Home returns the name and note in the return URL's fragment.
3. Back on the space, the browser generates their ECDH keypair and seals the
   name and note to each admin's public key (the same sealing reports use,
   `docs/moderation.md`). The server stores `join_requests(id, link_id,
   pubkey, sealed_intro, created_at, status)` and rate-limits by IP and link.
4. The joiner gets a **pending token** scoped to one thing: polling their own
   request's status. The server stores only its hash on the request row. It is
   not a device token, so it can't read threads, the roster, or blobs.
5. Approved, the page carries their name into the session (published locked
   under the instance key) and Eleven's welcome skips its name question; a
   signed-in joiner's space is saved to their account hands-free.

Where home can't run the name step (a self-hosted space with no home, or a
home older than contract v3) the page asks the name and note on its own form.

### Approve (admins only)

Only admins approve. Member invites stay a separate, named-person path.

Approving is a **roster change, not a key handover**. The existing key machinery
already does the rest:

- Every client that holds the instance key wraps it to any roster member who has
  a public key but no copy yet (`grantInstanceKeyTo` in `shell.js`, then
  `POST /api/instance-key`). A newcomer without a copy calls
  `POST /api/instance-key/nudge` to prompt the holders who are online.
- Default groups are open groups, and their keys reach members via `open_key`
  wrapped under the instance key (`joinOpenThread` in `internal/messenger/db.go`). So once a joiner
  has the instance key, they can open the default groups too.

One gap in that path matters here. Holders only wrap to people in their own
roster, which is their *connections* (people they share a thread with). A
link joiner shares no thread with anyone unless the space has default groups.
So the **approving admin's client wraps the instance key** to the new member's
public key as part of tapping "Let them in". The approve response returns the
key the server just published for that member, which is the same trust the
roster path places in it, and the admin's own decision names the person. The
holder path stays as the fallback.

So on Approve the server does what a first-device invite claim does today
(`claimKeyInvite`), in one transaction: create the user with the public key from
the request, insert a `device_tokens` row using the **pending token's hash** (the
joiner's existing token simply starts working as a device token), call
`joinDefaultThreads`, record lineage (`invited_by` = the approving admin, plus the
link id), and bump the link's `joins`. The approving admin's device is usually
online and is a holder, so the instance key normally arrives within seconds.

- **Manual (default):** admins see a "Requests to join" queue in the Admin app,
  decrypt the intros, and tap Approve or Decline.
- **Auto-approve (opt-in, per link):** the server approves as soon as the knock
  lands, subject to the guardrails below. No sidecar is needed, because approving
  never touches a key. The key still has to come from a holder that's online,
  and the space's Eleven sidecar is a holder that's always online
  (`docs/bots.md`). That gives "anyone can join instantly" with no admin awake.
  With no approving admin's browser in the loop, the connections gap above
  matters: a vetted bot sees the whole roster, so it can grant to someone it
  shares no thread with. Slice 4 must check that the Go sidecar actually
  answers instance-key nudges, and keep auto-approve off for spaces without
  such a bot.

Banned public keys (`bans`) and blocked IP bursts are rejected before the
request reaches any queue.

**Decline.** The request moves to `declined`, and the joiner's page shows a
plain "Your request wasn't approved" message. It says nothing about who
declined or why. That's no extra leak, because the branding card has already
shown the space exists. Declined rows (with their sealed intros) are deleted
after a short window, long enough for the joiner's page to read the outcome.

**Trust note.** The server is already the authority on who is on the roster,
and holders wrap keys to whoever it lists. A compromised server could already
add a fake member and have keys wrapped to it. Open links don't widen that gap.
`docs/tamper-evidence.md` is the work that closes it (signed membership
changes). Approvals should go into that journal like any other roster change.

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
| An approval | That request X became member Y. The instance-key grant that follows is the same wrapped blob every member gets, and the server can't open it. |
| A decline | That request X was declined. The sealed intro is deleted after the read-back window. |

This is the same class of connection metadata the roster already exposes. No
new plaintext, and no usable key.

## Guardrails

- **Off by default.** A space has no open links until an admin creates one.
- **Pause per link.** Pausing stops knocks on one link without killing its URL,
  and every flip is recorded in the moderation audit log. That makes it the panic
  lever when one leaked link draws a spam wave. Links deliberately don't follow
  the existing "invite pause" (the "Members can invite people" switch): that
  switch is off by default, so tying links to it would disable them in most
  spaces.
- **Revoke and rotate.** Each link is revoked on its own: revoking kills that
  `L` at once and leaves the others alone. Rotating a link mints a new `L` with
  the same label and policy, then revokes the old one. Pending requests on a
  revoked link stay in the queue for an admin to decide on, and are never
  auto-approved.
- **Expiry and cap.** An optional `expires_at` and `max_joins` are both shown
  in the Admin app with pluralised, localised counts ("3 of 50 joins used").
- **Seat cap on paid spaces.** Business is billed per seat
  (`docs/pricing-bands.md`), so an auto-approving open link could quietly run
  up a bill. Auto-approve stops at the space's paid seat count and falls back
  to the manual queue, with an inline notice to admins. It never auto-buys
  seats. The instance doesn't know its paid seat count today (cloud's meter
  sweep pushes storage caps, not seats), so until slice 4 sources it, auto-approve
  can't be turned on in per-seat spaces.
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
branding before any key exists). After approval it waits for the instance key
the same way any new member does. The approver side is the Admin app's request
queue. Approving is a plain API call, and the only crypto involved is unsealing
the intro, which goes through `LChatCore` the same as the web.

## Slices

1. Server: `join_links` + `join_requests` tables (additive), admin
   mint/list/revoke/rotate endpoints, the public link lookup (branding) and
   knock endpoint, the scoped pending token and its status poll, admin
   approve/decline, per-link pause, rate limits. Manual approval only.
   Go tests.
2. Web: the join page's knock mode + the Admin app's links list and request
   queue. The per-IP knock brake reads the last `X-Forwarded-For` element.
   On Carloku that's always the visitor, because the CARLOS edge restores the
   client's chain on a verified mesh hop. On the legacy router fleet,
   mesh-forwarded and relay knocks share one bucket (every hop re-stamps the
   header). That fleet is being retired rather than fixed, and the per-link
   brake still applies there (`knockBucket` in `internal/messenger/joinlinks.go`).
3. iOS, then Mac parity.
   🤖 **Built.** `/ask` is in the app links (`serveAASA`), and an ask link
   opens the same add-from-link sheet as an invite. `LChatCore/JoinKnock.swift`
   parses the link, seals the intro per admin, knocks and polls;
   `JoinKnockModel` drives the iOS `AskToJoinCard` and the Mac
   `MacAskToJoinStep` (words in `JoinKnockCopy`, matching the join page).
   The pending request, private key included, is parked in the Keychain, so
   reopening the link resumes the wait, and the app finishes an approved
   request on launch and on every return to the foreground. Once in, the
   name waits (`PendingLabel`) to publish under the space key, and Eleven's
   welcome skips the name question without saying "welcome back"
   (`WelcomeLanding.markPending(namedAtJoin:)`, the native `namedAtJoin`).
   The approver side needs nothing native: it's the Admin app.
4. Auto-approve: the per-link `approval = 'auto'` policy on the server, the
   seat-cap fallback (including teaching the instance its paid seat count), and
   the plain-language warning in the Admin app. No sidecar change is needed.
   🤖 **Built** (`internal/messenger/joinauto.go`). A link's approval is `manual` or `auto`;
   `auto` is refused (409 `no_bot`) unless a vetted bot with a device holds
   the space key (`hasKeyGrantingBot`), and a knock on an auto link is let in
   only while that still holds and the paid seats (`LCHAT_PAID_SEATS`, written
   by cloud) aren't all taken. Otherwise the knock waits in the queue like any
   request, and the join page says the space is full. Instant joins are
   pushed to admins in one batch two minutes after the first, and listed in
   the Admin app with "Say welcome" and "Remove from the space". The joiner
   still seals their name and note to the admins (it's the queue's copy if the
   link falls back), so the instant path costs nothing extra.
   Its first prerequisite: the Go sidecar answers a member's
   instance-key nudge by wrapping the key to that member's published roster
   key (`internal/bot/keygrant.go`), so a joiner who shares no thread with
   anyone still gets the key with no admin online. The Node reference
   (`agent/`) does not do this; Go is the sidecar that runs.

## Open questions

- Should link joiners be able to read history? Today they can (thread keys
  don't rotate). Hiding history needs per-thread key epochs, a separate design.

## Decided

- **Several labelled links** per space, not one (Paul, 2026-10-21).
- **Admins only** approve. Members don't (Paul, 2026-10-21).
- **Declines are told**, generically: "Your request wasn't approved" (Paul,
  2026-10-21).
- **Approval is a roster change.** It reuses the existing instance-key grant
  path instead of having an admin device wrap keys. That keeps auto-approve
  inside the server's existing authority, with no key ever passing through it.
