# 🤖 Accounts, sign-in & recovery — the anchor model

Status: **plan of record — phase 1 largely shipped** (decided with Paul
2026-07-16; status refreshed 2026-07-22). Live today: the six sign-in doors on
home (passkey, email code, Apple, Google, Microsoft, GitHub — the #1112 card),
identity anchors + ceremony proofs (`stateless.go`), the Sign-in options
management step, account combine/merge (#1098), sealed anchor sessions, and
the native passkey/Apple/email doors. 🤖 **Built 2026-09-25 (PR
`vault-device-key`): the web's device-held key** — rung 1 for browsers, so
a passkey is an optional extra way to unlock, never required (§ The
device-held key, below) — and 🤖 **approve from another device** for the
web (PR `approve-from-device`, rung 3; natively in PR
`native-approve-device`, with fresh anchor accounts' vaults — §
Approve from another device). Merged but dark: the synced DEK
(#1144, flag off pending the device matrix). Not built yet: the `/invite`
link redesign (the phase-0 locked-card rungs shipped on the Mac 2026-07-22;
native add-device mint/QR still open), owner anchoring at creation,
native approve-from-another-device, the recovery-passkey offer, and the native OIDC
doors (server legs done, client work open) — see *Phasing* below, per-item.
(The **paper recovery kit** that used to sit in this list was cut on
2026-07-25 — Paul: recovery is a passkey, never a passphrase or a printed
code; the recovery-passkey section below replaces it. 🤖 Reopened for a
*generated* word phrase on 2026-11-05 — § Phrase sign-in.)
This document supersedes the *Invariants* section of
`onboarding-and-home-server.md` — the "no email, no social login, ever" line —
after that invariant was field-falsified by real lockouts. Everything else in
that doc (the welcome page, the home server machinery, the blob schema,
enrolment, the fragility banner) remains accurate and in force; this doc is
about **what identifies a person and what brings their keys back**.

## Why we're revising a "permanent" decision

Passkey-only sign-in was declared a Day-1 invariant. Within a week of the
native apps leaning on it, two of our first users were locked out:

- The macOS ceremony sheet only reaches iCloud Keychain (plus QR/security
  keys). A passkey living in a Chrome profile or a third-party manager is
  invisible to it — the user sees "a passkey window and no way to enter a
  password."
- 1Password's macOS provider returns a PRF that doesn't match its own browser
  extension's for the same credential, so even a *present* passkey can fail to
  decrypt (the browser-handoff workaround exists because of this).
- The locked-space card offered exactly one rung ("Sign In with Eleven…") and
  a destructive one ("Remove from This Mac"). One-rung ladders read as "the
  app is broken", not "the design is working".

The root cause is architectural, not cosmetic: the passkey was doing **two
different jobs at once**, so any failure of the ceremony was total.

## The two jobs

Every mechanism in this design does one or both of:

1. **Identity** — proving you're the same person who enrolled. Lets the home
   server return your record and gates destructive operations.
2. **Keys** — holding or deriving the client-side secret (the KEK) that
   unwraps the vault **DEK**. The DEK decrypts the blob, which holds live
   sessions + per-instance private keys. Nothing server-side can ever do this
   job — that's the one rule.

| Mechanism | Identity | Keys | Notes |
|---|---|---|---|
| Passkey + PRF | ✓ | ✓ | today's model; elegant, and why its failure is total |
| Sign in with Apple | ✓ | — | stable team-scoped `sub`; can request no email at all |
| Email code | ✓ | — | ecosystem-neutral; blind-indexed (below) |
| iCloud-synced DEK item | — | ✓ | invisible; Apple-ecosystem only |
| Device key + approval | — | ✓ | transfers keys to a new device, given identity |
| Recovery passkey (manager / hardware key) | ✓ | ✓ | a second, independent credential; ecosystem-free |
| Guardian wrap | — | ✓ | DEK/credentials wrapped to another member's key |

An **identity anchor alone can never decrypt anything.** That single sentence
forbids the tempting shortcut (email-gated server escrow of the DEK) and
shapes everything below.

## The new invariants

What "no email, no social login, ever" weakens to — each line deliberate:

1. **Membership stays anonymous.** Joining a space requires no identifier,
   ever — invites remain the only membership door. No change from today.
2. **Ownership is anchored.** Every space's recovery chain must terminate at
   a member whose recovery survives total device loss — normally the owner.
   Practically: *creating* a space requires an anchor; *joining* one never
   does. The owner's anchor is a **pair**: an identity anchor (email, Sign in
   with Apple, or a successor — see the open slot) *plus* a key anchor (on
   Apple platforms the synced DEK rides along invisibly; otherwise a
   recovery passkey in a synced manager or on a hardware key).
3. **Providers attest; they are never the identity.** A third-party sign-in
   is at most a verifier of an anchor. Our record is a blind index (a hash) —
   there is no provider user-id column, no stored email address, and swapping
   providers never orphans an account.
4. **The server never holds a readable key.** No escrow of the DEK under any
   server-side or identity-gated key, ever — a compromised home server plus a
   passed email gate must still yield nothing. Recovery that "just works with
   an email" is only achievable by breaking the one rule; we don't.
5. **The home server stays strictly additive** (unchanged): no enrolment
   record → no requests to it, ever.
6. **Copy stays human** (unchanged rule): never "passkey", "PRF", "key",
   "escrow", or "backup" in UI. People sign in, save their spaces, and add
   ways back in.

## Account classes

| Class | Identity (job 1) | Keys (job 2) | Lost everything |
|---|---|---|---|
| **Owner** (anchored) | SiwA / email / successor | synced DEK, or recovery passkey | full restore via anchor pair |
| **Member, anchored** (optional) | same menu | same menu | same ladder as owner |
| **Member, identifier-less** | the key *is* the identity | passkey(s) or nothing | re-invite floor |
| **Guardian-managed** | none — guardian vouches | wrapped to guardian's key | guardian re-links, instantly |

- **Owner.** Whoever creates a space attaches the anchor pair at creation
  (or is nudged until they do — open decision). This lands the identifier
  exactly where accountability already lives: space creation is the abuse
  surface (quotas, reaping, billing), membership never was (invite-gated).
- **Identifier-less member.** Today's model, kept on purpose for
  privacy-maximalists: bootstrap by invite, optionally strengthen with a
  passkey (or several), accept the re-invite floor. This class is why
  the product can still truthfully say "no signup required".
- **Guardian-managed** — the family case. A child has no email and no
  passkey. The guardian's signed-in app mints the child's credentials
  (an add-device link / QR — machinery that exists today) and keeps a copy
  as a **managed entry in the guardian's own vault**. The child has *no home
  account at all* — no server record, no identifier, nothing collected
  (the right COPPA/GDPR-K posture by construction). Restore = guardian opens
  their app → managed member → "link this device" QR. The guardian's own
  recovery ladder is the redundancy: recover the guardian account and the
  managed entries come back with the vault. Disclosed honestly: a guardian holding a member's keys can read
  and act as that member — that is what guardianship *is*, and the UI says
  so at creation. (A later variant can give an older child their own home
  account with the DEK additionally wrapped to the guardian — the graduation
  path — but the vault-entry form is the v1.)

## What recovery restores — the ladder

Top rung first; each rung only matters when everything above it is gone:

1. **Any surviving signed-in device** — everything, silently (the cached DEK;
   today's silent sync). 🤖 On the web this is now the *device-held key*:
   each browser keeps its own wrap of the DEK, so an identity sign-in there
   opens the list with no ceremony (§ The device-held key).
2. **A synced key anchor** — a passkey that synced, or the iCloud-synced DEK:
   new device + one identity ceremony = full restore, zero surviving devices
   needed.
3. **Approve from another device** — a new device signs in with an identity
   anchor; an enrolled device gets a push ("Approve this Mac?"); on approval
   the DEK is re-wrapped to the new device's ephemeral key. This is the
   add-device flow wearing mainstream clothes (WhatsApp/Signal/Apple trained
   everyone on it) and is the workhorse for web and non-Apple platforms.
   🤖 Built for web↔web (§ Approve from another device): no push yet — an
   unlocked home page notices the request — and the person compares a
   6-digit code on both screens.
4. **A recovery passkey outside the ecosystem** — a passkey in a
   cross-platform manager or on a hardware security key, enrolled as one
   more way in. This is what survives losing a whole vendor account: it is
   deliberately not parked where rung 2 lives.
5. **Control-only recovery + the re-invite floor** — identity anchor alone.
   The owner recovers *control* of the space (see below) and can re-admit
   anyone; a re-invited member gets the **same stable thread keys re-wrapped
   to their new keypair by any live member's client, so full history
   decrypts**. What this rung cannot do: if literally every member's key
   material is gone (a solo space; a whole family's devices at once), the
   history is cryptographically sealed. That is the design working — and the
   reason invariant 2 requires the owner's anchor to be a *pair*, not an
   email alone.

## Sign in with Apple, precisely

The seamless path for the current (Apple-heavy) user base:

- **Request no email scope.** The stable team-scoped `sub` is the account
  key, stored as `HMAC(pepper, sub)` — nothing mailable, nothing to leak.
  Apple learns sign-in timing; we learn nothing new.
- **Pair it with the synced DEK.** The native DEK cache is deliberately
  device-local today (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
  `ios/LChatCore/.../Keychain.swift`). Storing the DEK *also* as a
  synchronizable iCloud Keychain item makes the key travel invisibly — same
  trust anchor as an iCloud passkey, zero WebAuthn ceremonies, and the
  third-party-provider bug class (the 1Password PRF mismatch) disappears
  because credential managers are never in the loop. *Built (issue #1089):
  `ios/LChatCore/.../DEKSync.swift` — a second item beside the device-local
  one (service `com.lchat.client.dek-synced`, added by addition, never
  delete-then-add), write-gated on the account holding a SiwA anchor.
  Build-flag gated, OFF by default until the device matrix passes.*
- **Job 1 gates job 2.** A synced DEK alone would auto-unlock on any device
  signed into the same Apple ID (family iPad on a parent's account). The
  synced item is used only after a fresh SiwA assertion for the matching
  hashed `sub`. Face ID on the SiwA sheet is the one visible moment. *In the
  built slice `DEKSync.release` is the item's only reader, called solely
  with the token a fresh SiwA verify just returned; release further requires
  the resolved account's anchor list to contain the very anchor the item was
  written under AND the DEK to actually open that account's blob.*
- **The honest trade, written down:** the "zero surviving devices" recovery
  trust moves *into* Apple's ecosystem (Apple ID + iCloud Keychain escrow)
  rather than being eliminated. That is exactly what the seamless experience
  buys, and the identifier-less class is the opt-out.
- **Web and non-Apple:** SiwA's web flow exists but presumes an Apple ID.
  🤖 The web's local mechanism is now the device-held key (below) — the
  browser plays the keychain's part — with passkey-PRF kept as an optional
  extra way to unlock, and rung 3 (approve-from-phone) to move the key to a
  new browser. The email/successor anchor is the ecosystem-neutral spine
  when it lands.

## 🤖 The device-held key (web rung 1)

**Decision (Paul, 2026-09-24): a passkey becomes an optional extra way to
unlock, never required.** Signing in with Apple/Google/Microsoft/GitHub/email
proves who you are; the person's *devices* hold the key. Built for the web in
`home/web/static/devicekey.js` (PR `vault-device-key`); the natives already
work this way (the keychain-held DEK).

- **Storage.** Each browser holds one ECDH P-256 keypair on the home origin;
  the private half is a **non-extractable** `CryptoKey` in IndexedDB
  (`home-device`), so script can derive with it but never read it out. The
  DEK itself is never persisted (still `sessionStorage` for the tab only).
- **Wire format — the keys map.** The blob's cleartext header gains one entry
  per browser: `"device/<id>": base64url(ephPub(65) ‖ iv(12) ‖ AES-GCM(k,
  rawDEK))`, `k = HKDF-SHA256(ECDH(eph, devicePub), salt "", info
  "lchat-thread-wrap")` — the messenger's existing thread-key ECIES, not new
  crypto. `<id>` is 16 random bytes, base64url (22 chars); `device/` can't
  collide with a passkey entry (base64url credential ids have no `/`). The
  browser's label ("Safari on Mac") and public key live **inside the
  encrypted object** (`obj.devices[<id>] = {label, pub, added}`), never in
  the header — the server learns neither which browsers you use nor any
  device's public key. **The contract every implementation keeps: readers
  skip entries they can't use; writers round-trip every entry and object
  field they don't own.** Pinned by `home/test/vault-keys.vectors.json`,
  read by both `home/test/devicekey.test.mjs` and LChatCore's
  `VaultKeysVectorTests.swift` (the native write paths — `sealRawObject`
  and, since this change, the typed `seal` — keep web device wraps and
  labels).
- 🤖 **A passkey's own entry, on the web.** A passkey can be on the account with
  no entry in the header: added while the list was locked, or while home was out
  of reach, or left out when two accounts were combined or the list was started
  fresh. It then signs the person in and leaves them locked out. So every passkey
  ceremony on the home page hands its PRF result to `homepasskeyentry.js`, which
  adds the missing entry while the list is open. If the list is locked, the
  derived key (a non-extractable `CryptoKey`) waits in that page's memory until
  something else opens it. Neither the PRF output nor the derived key is stored
  or sent. An entry that exists is never replaced, even when this passkey can't
  open it here: some password managers derive a different key in each app, and
  the entry may be right for another one. The passkey must still be on the
  account, checked before the save and again after it (`passkeyentry.js`). The
  native apps never add an entry by themselves: one made from an app's answer may
  not open in the browser, and it would never be replaced. There it takes a "Fix
  this". `/enroll` and `/restore` don't add one either.
- 🤖 **An entry the passkey can't open here.** Signing in on the home page then
  ends signed in: on the list if this browser's own key opens it, else on the
  locked screen, never on an error. That screen stops leading with a passkey for
  the rest of the sign-in (`passkeyTried` in `homephrase.js`, by credential id in
  `sessionStorage`): it leads with another device, or the phrase, and keeps the
  passkey in the sheet, because it may work in another browser. The entry stays.
  The line on that screen says which it was: a key that doesn't open here, or one
  that only signs in.
- 🤖 **"Fix this" (`homekeyfix.js`).** While the list is open, Sign-in options and
  Ways to unlock mark a passkey with no entry "Signs you in, but can't unlock".
  Fix this asks the browser for that one passkey (`askPasskey`: a challenge made
  in the page, so nobody is signed in and home isn't involved) and hands the
  result to `homepasskeyentry.js`. If the save fails, the derived key is still
  held, so Try again only saves. A key that can't derive one leads to the phrase.
  There is no Fix this for an entry that doesn't open here, because it may be
  right somewhere else.
- 🤖 **The same in the apps** (`PasskeyOpening.swift`): a passkey with no entry,
  or one that doesn't open, signs a signed-out person in and lands them on this
  device's own key or the locked screen, which stops leading with a passkey that
  was tried until the app is next started. Someone already signed in keeps that
  sign-in, since the passkey they picked may be another account's. When an entry
  doesn't open, the Mac still opens the browser by itself: 1Password's extension
  often answers with the key that works.
  The locked screen's line and the sheet say which it was, as on the web.
- 🤖 **"Fix this" in the apps** (`PasskeyEntry.swift`, `KeyFixView.swift`): the same
  step, in Ways to unlock, under the same rules (never replace an entry, check
  the passkey is on the account before and after the save, hold the derived key in
  memory only). It shows only where the app can ask for a passkey itself. The Mac
  app people download can't, because it has no `webcredentials` entitlement, so
  Fix this doesn't show there.
- **Flows.** A fresh account through any door mints its DEK in the browser
  and wraps it to that browser; the first space enrolment saves the blob
  with no ceremony (blob-existence stays the creation-eligibility gate). An
  identity sign-in — or a cold open on the 30-day stay-signed-in token — on
  a browser that has a wrap lands **unlocked**. Any legitimate unlock (a
  passkey, this tab's own session) adds the browser's wrap automatically.
  `/enroll`, session reuse and `/restore` (instance restores) all use it.
  The sign-in-first invite's key step (`ensureVaultKeyForJoin`, #1555) goes
  quiet: a fresh joiner's key was minted in the browser at sign-in, so the
  join heads straight back and `/enroll` writes the first list silently —
  no Face ID. Only a browser that can't keep a key, or a sealed list this
  browser can't open, still sees a step.
- **Substitution defence.** Anyone who knows a device's public key could
  wrap a DEK *of their choosing* to it; a compromised server that also
  served a vault sealed under that DEK would have the browser save new
  spaces under a key the server knows. Two walls: the public key never
  leaves the encrypted object, and each browser keeps a short list of **DEK
  check values** (`SHA-256("eleven-home-dek-check-v1" ‖ DEK)`, 16 bytes)
  recorded only on legitimate arrival (minted here, opened by a passkey, this
  tab's session, an approved hand-over). A device wrap that opens to an
  unlisted DEK is refused and the list stays sealed.
- **The honest trade.** The previous web line — "a stolen disk yields
  membership, never plaintext" — is deliberately relaxed to the native
  posture: a stolen, unlocked browser profile *plus* its persisted sign-in
  opens the saved list, exactly as a stolen unlocked phone does. OS disk
  encryption and the browser profile are the boundary; signing out deletes
  the key. Browsers that evict storage (Safari's 7-day rule for sites not
  added to the Home Screen, private windows) simply fall back to landing
  sealed — never to anything worse.
- **Sign-out and removal.** Signing out deletes the device key and removes
  its wrap from the header (a header-only rewrite — no DEK needed; best
  effort, never blocking). Nothing ever removes the **last** entry, and when
  this browser is the only way in, sign-out says so first, inline. *Your
  devices* (account menu) lists every browser that can unlock, with Remove.
  🤖 Since PR `device-removal-signout`, Remove **sticks**: the removed device
  is signed out of home and must be approved again (§ Removing a device,
  below). **Removal is still not revocation:** a removed browser that kept a
  copy of the DEK can still open blobs sealed under it until the DEK
  **rotates** — a follow-up, because every passkey wrap needs its own
  ceremony to re-wrap (device wraps can be re-made from the stored public
  keys without their devices present).
- **Size.** Each device wrap costs ~200 header bytes; `devicekey.js` caps
  them at 20 per vault (refuse, never evict) and the home blob cap rose from
  18 to 24 KiB to fit them beside a handful of passkeys.
- **The nudge.** While exactly one thing — this browser — can open the list,
  the home page offers "Add another way to unlock" inline (snoozable), which
  today means a key in a password manager or on a security key (rung 4) —
  rung 3 (approve from another device) is the other route: signing in on a
  second browser and approving it from this one makes two ways in.

## 🤖 A second way in, at sign-up

An Apple, Google or email sign-in makes the account's first key silently and
keeps it on one browser or phone. If that device loses it, nothing opens the
list again. So a save that adds a space and leaves **only device keys** owes the
person a key that isn't tied to a device: "Make sure you can always get back in".

- **Web.** `/enroll` is where every join and every new space writes the list.
  After the save it parks the trip (`wayin.js`) and sends the tab to the home
  page, which shows the step (`homewayin.js`) and then goes on to the space. The
  first row names who keeps the key: iCloud Keychain in Safari and on iPhone and
  iPad, "your password manager" elsewhere. A manager that can sign in but can't
  hold a key (no PRF) leads to the phrase.
- **iPhone, iPad and Mac.** `WayIn` (LChatCore) shows the step over the app once
  a push has added a space. It offers the phrase. When iCloud Keychain carries
  the key (`DEKSync`, still off), an Apple sign-in needs no step.
- **It comes after the save.** Home refuses a phrase on an account's first
  write, and an empty list is never written (having one is what lets an account
  create spaces). Keep both rules.
- **Read from the keys, never from "we showed it".** `hasWayInBeyondDevices`
  decides. The owed mark only says when to look, so closing the tab or the app
  half-way brings the step back.
- **Skipping takes two warnings and a tick.** The words are one table
  (`lockoutcopy.js`, `LockoutCopy.swift`), pinned together by a test.

## 🤖 Start fresh (when nothing opens the list)

The locked screen shows one message, one button and one quiet link
(`lockedscreen.js`, `LockedScreen.swift`). The button is the best way in this
account has: a saved key, then another device, then a phrase. The link answers it
("Use your phrase or another way", "I don't have another device", "I've lost my
phrase") and always opens the same sheet, "Other ways in", so the screen always has
a way on. The sheet lists what else the account has, a ready-made message asking
someone for a new invite, signing in to a different account, and the support code. When nothing they have opens the
list, it also offers **Start fresh**: keep the account, make a phrase, and begin a
new, empty list.

- **Offered only when we know.** `waysBack` (`lockedout.js`, `StartFresh.swift`)
  needs both the list's keys and the account's sign-in methods. If either read
  failed, or there's a kind of key this build doesn't know, it isn't offered.
- **A saved key that was tried counts too.** A passkey with a key to the list
  normally stands in the way of starting fresh, because it opens the list. Once
  every one of them has been used here and didn't (some password managers derive a
  different key in each app), it's offered, and the first warning on "Start fresh?"
  says to try where the key was saved. Return never starts it: focus is on the
  heading, and no button is the default.
- **Losing a phrase counts.** We can't tell a lost phrase from a saved one, so when
  a phrase is the only thing left, a quiet "I've lost my phrase" leads to the same
  screen, which warns that the old phrase stops working. The new one replaces it.
- **One step at home.** `POST /api/phrase/fresh` (`home/startfresh.go`) takes the
  same proof, signature and version check as making a phrase. It sets the old
  locked list aside and saves the new one with the phrase's key together, so
  there is never a moment with no list or with a phrase that opens nothing.
- **The old list is held for 30 days, then deleted** (`home/heldblobs.go`). Home
  holds the same ciphertext it already had. Older saved versions are deleted at
  once. A sweep runs at boot and daily.
- **A device that turns up brings its spaces back.** It finds that its key no
  longer opens the list, says why, and asks to be unlocked. After that a browser
  reads the held list with the key it still has and adds those spaces to the new
  one (`GET /api/blob/held`). An iPhone or Mac keeps its spaces on the device, so
  it just saves them again.
- **So does a saved key.** The held list keeps its entries, so a passkey that opened
  the old list still does, wherever it derives the same key. When one is used, its
  derived key waits in memory until the new list is open, is tried on the held
  lists, and is dropped (`heldlist.js` + `homeheld.js`, `HeldList.swift`). It works
  on every surface for the 30 days, however many times it's needed. Another
  account's passkey finds no entry, and home hands an account only its own lists.
- **The new list is never replaced.** Spaces are added to the newest saved copy, over
  the version it was read from, up to five tries. A space already there with
  its key keeps its new membership, and one removed since stays removed. One that is
  there without a key (only its address) gets the old key, and keeps its name, star,
  archive and place: the rule in `savedmerge.js` (`HeldList.swift` has the same one),
  because home deletes the old list. Every way into the new list stays as it was.
- 🤖 **Combining accounts keeps it going.** The merge hands the other account's held
  lists to the one that stays (`merge.go`). The date that says to look for them was
  inside the other account's list, so the page writes it into the list that stays
  before anything is deleted (`withHeldFrom` in `lockedout.js`). It asks home when
  they were set aside, so this works even if the other list can't be opened here. If
  this account's own list is locked, it can't be written, and the old spaces don't
  come back by themselves.
- **Home learns only that it happened.** "Started fresh" is written inside the
  encrypted list (`fresh.at`), which is how a new device knows to say "rejoin
  your spaces".

## 🤖 Approve from another device (rung 3)

Built for the web in PR `approve-from-device` (`home/approvals.go` — the
relay; `home/web/static/approvals.js` — the exchange; `home.js` — both
screens). A browser signed in with an identity anchor that can't open the
list ("sealed") asks; a browser where the list is already open approves; the
DEK crosses wrapped to a key only the new browser holds, which then adds its
own device wrap (rung 1) so it never needs asking again.

**The exchange** (one-shot P-256 keys on both sides, private halves
non-extractable; byte strings base64url; `H1`/`H2` are SHA-256 with the
labels `eleven-approve-commit-v1` / `eleven-approve-sas-v1` prefixed):

1. New device N: `POST /api/approvals {commit = H1(pubN ‖ nonceN)}`.
2. Approver A, on the person's "Review": pins that commitment, then
   `POST …/contribute {pubA, nonceA}`.
3. N sees pubA/nonceA and `POST …/reveal {pubN, nonceN, label}` — its name
   ("Safari on Mac") ECIES-sealed to pubA, so the relay never reads it.
4. A checks `H1(pubN ‖ nonceN)` against the commitment it pinned in step 2
   (never anything the relay says later); a mismatch is refused outright —
   there is no Approve button for it.
5. Both screens show `code = uint32be(H2(pubN ‖ nonceN ‖ pubA ‖ nonceA)[0..4])
   mod 10⁶`, as "123 456".
6. On A, the person taps **Approve** (codes match): `POST …/approve {wrap}`,
   `wrap = pubA ‖ iv ‖ AES-GCM(HKDF(ECDH(privA, pubN), "", "lchat-thread-wrap"), DEK)`
   — the existing ECIES layout, with the approver's *committed* key standing
   in for the ephemeral one.
7. On N, the person taps **The codes match**; only once that tap AND the
   approval are both in does N `POST …/claim` (single use — the request is
   deleted), check `wrap[0..65] == pubA`, unwrap, open the blob, and add its
   own device wrap.

**Threat analysis — a compromised home server (the relay).** It sees every
value in transit and can drop, delay, replay or forge any of them. It never
receives a usable key: pubN/pubA are public, nonces are public once revealed,
the label and the DEK only ever travel ECIES-encrypted to keys whose private
halves never leave the browsers. To get the DEK it must make A wrap to a key
*it* holds; to plant a DEK it knows (so N later saves new spaces under it) it
must make N accept a wrap *it* made. Both mean sitting in the middle with its
own keys — and then the two screens show codes computed over different
inputs:

- **Why naive codes fail.** If the code were just `H(pubN)` truncated, the
  relay could generate keys offline until its own key's code collides with
  the real one (~10⁶ tries — seconds). That's grinding; the commitment
  removes it.
- **Why commit-then-reveal holds.** Toward A, the relay must present a
  commitment (its fake N) *before* A picks nonceA; A pins it, so the relay
  can't change pubN′/nonceN′ after seeing nonceA — A's code is then fixed by
  a random value the relay didn't control. Toward N, the relay must present
  pubA′/nonceA′ *before* N reveals nonceN (hidden behind the commitment, 256
  bits) — so N's code is random from the relay's view when it commits. The
  two codes agree with probability 10⁻⁶ per attempt, and every attempt is a
  visible mismatch on a person's two screens, on a single-use request.
  (This is the standard MANA-IV / Vaudenay SAS construction.)
- **Why both taps.** A's Approve guards the DEK going *out* to a key the
  person can't see. N's "The codes match" guards N against adopting a DEK the
  relay chose by impersonating an approver (it could answer N on its own with
  any pubA′ it likes; only the person's comparison catches that). N's wrap
  check (`wrap[0..65] == pubA`) ties what N adopts to the pubA its code
  covered, so the relay can't swap the wrap after the codes matched.
- **What the relay CAN do:** deny service (drop requests, decline them,
  expire them) — it can do that to the whole account already; learn that an
  approval happened and when (timing metadata, like any sign-in); and show A
  a bogus request — harmless, because a request nobody is making shows a code
  nobody can match (the card says "Only approve it if you're signing in there
  right now").
- **A stolen sign-in.** Someone who passed an identity anchor (a phished
  email code) can *ask*. They still need the person to approve on a device
  they hold and to read them the code — the same social-engineering surface
  as every approve-on-your-phone flow; the copy names the risk.
- **The relay's own limits:** link-token auth for every call, requests scoped
  to one account (another account's id reads as 404), a device can't approve
  itself, the first approver wins and only it can approve, the commitment is
  re-checked server-side (hygiene, not trust), 10-minute TTL, at most 3
  requests in play per account (🤖 one per device: asking again replaces it;
  declined ones, and ones whose device has been quiet for 90 seconds, don't
  count), the approver takes up the newest, opening throttled per account (5, then one per two
  minutes — per account, not per IP, because behind the router every caller
  shares one address), 2 KiB bodies, points validated on-curve, the wrap's
  length and sender checked. State is in memory only (a restart means asking
  again; ciphertext never touches disk). Polls authenticate through a 30-second
  cache so an object-store backend doesn't pay two reads per poll; writes
  always authenticate against the store.

**Wire contract** — `home/test/approve.vectors.json`, read by the web
(`home/test/approvals.test.mjs`), the relay (`home/approvals_test.go`) and
LChatCore (`ApproveVectorTests.swift`, against `HomeApproval.swift`).

**Owed — natives (iOS first, Mac in the same change).** The wire helpers are
in LChatCore and pinned; what's left is UI plus HTTP:

1. *Approve* on iOS/Mac: while the spaces list is visible, poll `GET
   /api/approvals` (15 s, and on foreground); show "A browser is asking to
   open your spaces" → Review → contribute → wait for the reveal → verify the
   commitment you pinned → show the code + "Approve <label>?" → wrap with
   `HomeApproval.wrapForNewDevice(dek:pubN:privA:)` from the keychain DEK.
2. *Consume* on iOS/Mac (a native that signed in with Apple/email/OIDC and
   finds a sealed list): open a request, show the code and "The codes match",
   claim, `HomeApproval.openHandover`, then store the DEK in the keychain as
   any other unlock does.
3. *Fresh anchor accounts* (the open question from #1556): a brand-new
   Apple/email/OIDC account on iOS/Mac has no vault, and nothing native
   creates one. The natives must mirror the web: mint the DEK in the app,
   keep it in the keychain, write the first blob when the first space is
   saved — and also add a `device/<id>` entry (the DEK `ECIES.wrap`ped to an
   app-held P-256 key, plus an `obj.devices[id] = {label, pub, added}`
   label) so the account is never keyless and the web lists the app under
   *Your devices*. Format: `home/test/vault-keys.vectors.json`.
4. Push ("Approve this Mac?") instead of polling, once there's a home → device
   push path. A device-local notification while the app is open is enough for
   v1.

🤖 **Built natively (PR `native-approve-device`, stacked on this one): items
1–3, iOS and Mac together; 🤖 item 4 (push) is built in PR `approval-push` —
§ Approval pushes, below.** LChatCore carries
the shared logic so the two apps stay thin:

- `HomeDeviceKey` — the app's own P-256 device key (keychain, ThisDeviceOnly,
  wiped at sign-out), the keys-map naming, the DEK check value and its
  trusted list (the same substitution refusal as the web), and the label —
  "Eleven on iPhone" / "Eleven on Mac", parallel to "Safari on Mac".
- `HomeDeviceSync` — `landAnchor` (the web's `enterAnchorSession`: a fresh or
  vault-less account mints its DEK on the device, marked `fresh` on the
  session; a vault holding this device's trusted wrap opens silently; else
  sealed), the first vault (written by the first space save with
  `If-Match: 0`, this device's wrap + label as its one way in; if another
  device's vault won the race the fresh session demotes to sealed instead of
  overwriting anything), the device wrap added at every unlock moment (cap
  20, refuse never evict), and sign-out's header-only retirement of it
  (never the last way in — sign-out warns inline when this device IS the
  only way in).
- `HomeApprovalFlow` / `HomeApprovalModels` / `HomeApprovalViews` — the two
  state machines (twins of `approvals.js`, ported test for test), the relay
  calls, and the shared SwiftUI surfaces. The approver's copy names an app by
  its device ("Approve this iPhone?") and a browser by its name ("Approve
  Safari on Mac?").

Where it shows: the locked screen (above) runs it in place, on iOS first run,
the add-from-link sign-in step and the spaces home's "Unlock your spaces" sheet,
and on the Mac's first run, Settings and the locked pane. An unlocked app polls its
inbox every 15 s while in the foreground (iOS) or active (Mac, one inbox for
all windows). A new request brings up a screen of its own: a sheet on iOS, a
small separate window on the Mac (below). "Approve a new device" in the account
menu (iOS) or the rail's menu (Mac) goes back to it, with a dot while one waits.

**Allow is always deliberate**, on all three. The code is what a screen reader
reads first, never Allow, and Allow doesn't count until the code has been up for
0.8 seconds. A code never changes while someone is comparing it: if the device
asks again, the screen says "The device asked again." and offers the new code.

**The Mac window** (`MacApprovalWindow.swift`, mockup 12) comes up while the
person is doing something else, so it takes nothing from them. It never takes
the keyboard by arriving or by a click. Return never allows, and Space does only
after Tab has been pressed in that window; until then no button there can have
the focus, and the first Tab starts at the top one. Closing it isn't an answer. VoiceOver
is told the question and then the code, since the window has no focus to move.
While Eleven is behind other apps only the notification shows, and the window
waits until the person comes back. `ApprovalWindowTests` holds all of this.

## 🤖 Approval pushes

**Decision (Paul, 2026-10-03):** home may store which devices' push
registrations belong to an account, so a new device's approval request can
ping the person's OTHER devices instead of waiting for one of them to have
Eleven open. Built in PR `approval-push` (`home/approvalpush.go`,
`homepush.js` + `home-sw.js`, LChatCore `HomePush`). The 15-second poll
stays as the fallback for everything.

- **Registering.** A signed-in, *unlocked* device registers its push
  address with home under its link token (`POST /api/push/register`): the
  iPhone app its APNs device token (at most daily, and on every new sign-in
  or token); a browser its Web Push subscription, after the person taps
  **Turn on notifications** in *Your devices*. One registration per link
  token; it dies with the token — sign-out unregisters (`POST
  /api/push/unregister`), a device removal's revocation drops it
  (§ Removing a device), and home expires one it hasn't heard from in 60
  days. Browser endpoints must be a known push service (FCM, Mozilla, Apple,
  Windows) — the allowlist is home's SSRF guard.
- **Pinging.** When a device opens a request (`POST /api/approvals`), home
  pings every registered device of that account **except the one asking**
  (matched by its link token), off the request path, at most a few times
  per account before slowing to one every two minutes. iPhone: through the
  central APNs relay with home's own relay token, asking for the relay's
  fixed approval banner. Browser: a Web Push signed with home's VAPID pair,
  shown by the home page's service worker (`/sw.js`). Dead addresses (410)
  are pruned.
- **Generic by construction.** "A device wants to open your spaces" / "Only
  allow it if you're setting it up right now." — no device name, no code, nothing about the account. The words
  live in `internal/apns` (APNs) and the service worker (web); **neither
  reads anything from the push**, and the relay ignores any title/body a
  caller sends on this path. Tapping opens the approval view: the app's
  inbox (inline, as before), or the home page at `#approve`. The request
  and its code are then fetched over the authenticated relay, exactly as
  when polling.
- **The Mac** has no APNs today (no push entitlement, and the relay signs
  for the iPhone app's topic only), so it watches for requests itself —
  every 15 s while Eleven is in front, every 60 s behind it — and raises the
  same banner as a local notification when Eleven isn't frontmost, the way
  it banners chat. Adding APNs to the Mac would need a Mac push entitlement
  and a second relay topic; not in this change.
- **What home newly holds (metadata, not content):** for each registered
  device, its APNs device token (+ sandbox flag) or Web Push endpoint (+ the
  subscription's two public encryption parameters), filed under the link
  token that registered it — so home can tell which push addresses belong to
  one account, and when an approval was asked for (it already knew that).
  The APNs token is the same one every space the person is in already
  holds. None of it opens anything. The relay, as before, sees a device
  token and a fixed banner per push (`docs/push-relay.md`).

## 🤖 Two keys to one space (the apps)

Someone who joins a space again gets a new key, and another of their devices may
still hold the old one. The apps used to write their own key over the saved
list's whenever they saved anything, so a star on a phone could put the old key
back. The rule now (`SpaceKeys.swift`): a device replaces a saved key only when
the person joined the space on that device, that key hasn't been saved yet, and
the list still holds the key it held then. Otherwise the list keeps its key and
the device keeps its own, so nothing is lost by guessing. The Mac, which takes
the list's key when it refreshes, never does so over a key it hasn't saved.

With the same key on both sides, each device keeps its own token. The Mac used
to take the list's, which is usually another device's, so signing out there
ended the Mac's session.

A token can stop working: signed out elsewhere, or the person was removed and
invited again, which leaves this device with a key the space no longer knows.
When the live connection answers 403, the app asks the space itself (`/api/me`),
because the hosting edge can answer 403 on its own. If the space says "not a
member", a dead token is never saved, and the app reads the list again at once.
If the list has another key or token for that space, the app asks the space about
that one too, and takes it only if the space says it belongs to a member. If that
replaces a key the list has never held, the old one is set aside in the keychain,
not discarded. The iPhone and the Mac follow the same rule.

If the list has nothing that works, as when someone was removed and not invited
back, everything stays on the device to read, and the app says the space has
signed them out (`SignedOutBySpace.swift`). The line takes the message box's
place in a chat, and on the iPhone it's above the space's chats too. It needs the
space's own refusal and a list read since, so a lost connection, an error or a
sleeping space never shows it. Someone who isn't signed in to Eleven, or whose
list is locked, isn't told yet.

Every chat kept in memory is tied to its token as well as its thread key, so an
open chat is built again when the token is replaced. The chats already on the
device stay in the list until the space answers with the ones this person is in
now. Chats they are no longer in then leave the list. With the same key, that is
all of them kept; with a new one, only the chats they have been added to since.

Starting fresh replaces the list, and home deletes the old one after 30 days. So
when the list's "started fresh" date changes, the keys the old list held stop
counting as saved until the new list turns out to have them. A device that holds
one keeps it, and sets it aside if the list's key ever replaces it, or if the
person joins the space again there. The device still remembers that the old list
held them, so none of them is taken for a newer key. Combining two accounts can
change the date on a list that was never replaced: that list still has its keys,
so the next read settles it.

Signing out of an app removes its keys, and one the list has another key to
can't be fetched back by signing in again. So the app says which spaces that's
about before it signs out (`KeysLost.swift`), and the person decides. That
replaces the usual question. When this device is the only way into the list,
that comes first and the keys are asked about once the save is done. A key made
by joining here isn't mentioned, because the save before signing out takes it.
Nor is a space the list has never had a key to: that save either puts it there
or says it couldn't.

One thing is still open: a list with two keys to one space holds only one of
them. Keeping both is a later step.

## 🤖 Removing a device (it sticks)

**Decision (Paul, 2026-10-03, option B):** removing a device from *Your
devices* must stick. Before, Remove only dropped the device's wrap from the
header: the device stayed signed in to home, and an app that kept the DEK
in its keychain quietly added its wrap straight back on its next launch.
Built in PR `device-removal-signout` (`home/devicesessions.go`,
`devicekey.js § removal`, LChatCore `HomeDeviceRemoval`), on web, iOS and
the Mac. Removing another device now does three things:

1. **The vault edit.** Its wrap and label go, and an encrypted **tombstone**
   stays inside the object: `obj.removedDevices[<id>] = <epoch ms>`. A
   tombstone is in force while it's at least as new as the device's own
   `obj.devices[<id>].added`; a re-add stamps a fresh `added`, so a merge
   that drags an old tombstone back in can't undo it (the space-tombstone
   rule). Save races union tombstones and never let a removed device's wrap
   ride back in. Capped at 20, newest kept. Writers that don't know the
   field round-trip it, like every other object field.
2. **Sign it out.** Every unlocked device binds its home session to an
   opaque tag only a DEK holder can derive:
   `revokeKey = SHA-256("eleven-home-device-revoke-v1" ‖ DEK ‖ deviceId)`,
   `tag = SHA-256("eleven-home-device-tag-v1" ‖ revokeKey)` (`POST
   /api/device-session {tag}`, once per sign-in). The remover derives the
   removed device's `revokeKey` and presents it (`POST
   /api/device-session/revoke {key}`); home hashes it to the tag and revokes
   that account's link tokens bound to it. The revoke goes first, so a
   failure changes nothing and Remove can simply be tried again.
3. **The removed device forgets.** Its next call to home is a 401 carrying
   `X-Eleven-Session: removed`; an app holding the DEK also checks its
   tombstone whenever it opens the vault. Either way it deletes its device
   key and cached DEK, signs out of home, and says so ("This browser was
   removed from your Eleven account…"). It has to be approved again to
   open the saved spaces. Its **local space data stays**: it isn't removed
   from any space, and the copy says so honestly. A browser's space tabs
   keep working until they're signed out there; an app keeps its spaces,
   which stop syncing.

**Explicit vs automatic.** Only an unlock a person just did on that device
— an approval from another device, or a key in a password manager or on a
security key — may clear its tombstone and re-add it. An automatic re-add (a
cached session, a cold open, an app launch) that finds its tombstone signs
the device out instead. A fresh approval therefore "clears the tombstone";
in practice a removed device has also deleted its key, so it comes back
under a new id.

**Guards.** Nothing removes the last way in (the remover refuses, as
before). Removing *this* device is signing out — its row offers **Sign
out**, with sign-out's own only-way-in guard.

**What the server newly holds (new metadata, not content):**

- one opaque 32-byte **device tag per link token** — it groups one device's
  sessions. It isn't the device id, can't be linked to a keys-map entry
  without the DEK, and reveals nothing about the vault;
- the **hashes of revoked link tokens**, with when, for a year (50 per
  account on the object store), so the removed device hears "removed"
  rather than a plain 401;
- at removal time, the removed device's `revokeKey`: a one-way hash of the
  DEK, useless without it.

Revoking needs the DEK (to derive `revokeKey`), not just a link token, so a
stolen link token alone still can't sign anyone else out. Binding can only
ever make the caller's own token revocable.

**Honest limits.** This signs a device out and makes the apps forget; it is
**not** cryptographic revocation. A removed device that copied the DEK (a
tampered client, a forensic copy) can still open blobs sealed under it until
the DEK **rotates** — option C, a separate follow-up. A device that never
bound a session (a build from before this change) can't be signed out
remotely; its wrap and the tombstone still keep it from opening or quietly
re-joining the list. And once the synced DEK (#1144, flag off today) is
switched on, an Apple device sharing the person's iCloud keychain can read
the DEK back from that synced item after a removal — by design it's the same
person's keychain, and deleting the synced item would also delete it from
their other Apple devices, so removal doesn't touch it. Revisit alongside
DEK rotation before that flag ships.

## 🤖 Each browser has its own token for a space

A space knows a browser by its token, and the saved list holds a token for
each space. Until December 2026 a browser that restored a space from the list
kept using the list's token, and so did the browser that first saved it.
Signing out in any of them cancelled it for all of them and for the list,
which locked people out of spaces whose key they still had.

Now the list's token is the list's:

- A browser holding it asks the space for its own at the next load, before it
  connects (`web/static/owntoken.js`, `POST /api/device/token`). That covers
  a restore, a first save, and browsers that saved themselves before this.
- The space marks the list's token as `saved`. Signing out never cancels a
  saved token, so the list can't be left holding a dead one. Removing the
  member still ends every token they have.
- If a browser can't get its own token, it carries on with the list's, says so
  when it signs out, and tries again at the next load.
- Saving again hands over the same list token, never the browser's own.
- Saving from another browser that holds the same key, one added with "Add a
  device" for example, puts that browser's first token on the list and asks
  nothing (`home/web/static/savedmerge.js asksFirst`). Everything else on the
  list stays as it was, archived or starred included. The token it replaces
  isn't cancelled, so an app or a browser that has it carries on. "The same"
  means both private keys: if only one copy has a post-quantum key, or they
  have different ones, the person is still asked before anything is replaced.

**The device count** (`device_count` in `/api/me`) leaves out the list's token
unless something has connected with it in the last 90 days, which is an app
restored from the list. Other tokens stop counting after 90 days without a
connection. A closed private window looks just like a laptop that's shut, so it
counts until then.

**What signing out asks** (`web/static/signout.js`) depends on how the person
would get back in, and never promises what the browser doesn't know:

- *Saved to your account*: only when home confirmed a save of this session's
  own key, or the browser was restored from the list. It's kept beside the
  list's token (`owntoken.js savedHere`) and goes when they sign out. The
  browser can't see the list, so it doesn't know if the space was taken off it
  since. So the plain answer is only for the 10 minutes after home confirmed a
  save on this page. After that, or after a reload, it doesn't promise the
  space is on the list, and offers to save it first.
- *Only on this device, lost for good*: only when the space knows of nothing
  else that could hold the key (`only_here` in `/api/me`). Any other token
  counts, however old, and so does an unopened add-a-device link.
- Everything else, including a space that doesn't answer, gets the middle one:
  not saved, and coming back takes another device. A browser that saved before
  December 24, 2026 gets it too until it saves again: all it kept was a flag
  that didn't say whose key was saved and outlived signing out.

**Saving again.** "Save to your Eleven account" is always in the space's menu,
for someone who started fresh or took the space off their list. Setting out to
save clears the old "saved" until home confirms the new one, so a trip that was
cancelled doesn't count: signing out then says the space isn't saved, even if
the old entry is still on the list. An installed web app finishes the trip in
another window, so it asks home whether the save landed (`backup.js
waitingOnHome`), for up to 30 minutes, which is as long as home remembers.

**Not once the space has signed them out.** The key this browser holds opens
nothing any more, and saving it could replace one that works. So the menu item
goes, `launchEnrol` does nothing, and signing out offers no save. It says what
the line in the chats says: ask an admin for a new invite.

**No pile-up.** A member can hold 10 of these browser tokens. After that, ones
unused for 90 days make room; if there are none, the browser keeps the list's
token.

**The apps don't do this.** Signing out of an app never cancels a space's
token, so an iPhone or Mac can share the list's without harming anyone. Two of
them sharing it count as one device.

**What this doesn't fix.** A list whose token was already cancelled still needs
a device with a working token, or an admin. "Remove" in *Your devices* works as
before: it never signed a browser out of the spaces themselves.

## 🤖 Two keys to one space

A list holds one key for each space. Someone who was removed and invited back,
or joined again in another browser, has two, for two different members. Saving
the second asks which one to keep (`home/web/static/twokeys.js`):

- **Both work, or the page can't tell:** it says what replacing the saved key
  would lose, and keeping is the main button. Afterwards it says this browser's
  key isn't saved, and goes back to the space.
- **The saved key has stopped working, and this one works:** saving this one is
  the main button.

**It always asks,** even when the saved key opens nothing. Anyone can make a link
to `/enroll`, and the key in it could be somebody else's.

**How it knows.** The browser asks the space, at `/api/me`, about each key's
token. Home's server isn't involved. "Stopped working" means one thing: the
space's own 403 with "not a member". No answer in 5 seconds, an old space, one
with another home, or any other reply counts as "can't tell".

**What a hostile link could learn.** The list's token only goes to the address
saved beside it. A link has to name exactly that address to be asked about at
all, redirects are refused, and the page limits its own connections to home and
that one origin (`limitConnections`), because home's server can't know which to
allow. The way back uses the list's address too, not the link's.

**What the space learns.** It's asked about two of its members from one browser,
moments apart, so whoever runs it could work out they're the same person. It's
asked about the link's key first, and unless that one is a member's, the list's
key isn't mentioned. Someone who runs a space could still send a member a link
to it, and learn which member opened it if that person saved the space.

## 🤖 When a space signs someone out

An admin removes a member, or their token is cancelled some other way, and the
space stops accepting that browser. It used to say "Reconnecting…" for as long
as the page was open. Now one line says so (`web/static/turnedaway.js`): in a
chat it takes the composer's place, and it's above the space's chats when no
chat shows it. The chats this browser has kept stay readable.

- **It hears at once.** Removing or banning someone closes every connection
  they have, once the removal is saved, and signing a token out closes the ones
  opened with it (`hub.go dropUser`, `dropToken`). Nothing was reaching them by
  then; this is so the page or app tries again, is refused, and says why. The
  apps and bots wait longer after each refusal, up to a minute.
- **Only the space's own word counts.** When the socket won't open, the browser
  asks `/api/me`. The one answer it believes is 403 with "not a member", which
  the space gives only when the token isn't there, never when it couldn't look.
  A space that's asleep, broken or out of reach, and a refusal from anything in
  between, change nothing.
- **Not when there's a better way in.** If this browser also knows the saved
  list's token for the same key and that still works, it goes back to it and
  says nothing. If the person signed out or joined again in another tab, the
  page loads again instead. A page inside the iPhone or Mac app never does: the
  app gives it its token, so it would only be refused again, over and over.
- The browser can't see the saved list itself. If someone has already joined
  again somewhere else, their list may hold a key that works, and this browser
  won't know.

## Handoff: onboarding that travels

The goal (Paul, 2026-07-16): with identity at the *front* of onboarding, a
person can start joining on the web and finish in the app — or the reverse —
**without losing any fidelity**. Identity-first is what makes this nearly
free:

- **Today's order strands progress.** Claim-first-save-later means the
  claimed credentials, chosen name, and onboarding position live in one
  browser until the person explicitly enrols — the "Open in Eleven" jump has
  to smuggle state across (the fragment parked in `sessionStorage`, the
  enrolment popup dance).
- **Identity-first inverts it.** Sign in is the first step (one Face ID via
  SiwA on Apple devices), so every artifact of onboarding lands in the vault
  *as it is created*: the claim writes the credential entry in the same
  breath (the old doc's "golden path", now the default because sign-in got
  cheap). The vault is the handoff bus.
- **Fidelity is then free, not built.** Once keys + session cross via the
  vault, the rest follows automatically: the onboarding conversation is
  messages in a thread and mini-app state snapshots, both of which sync to
  any device holding the keys. Jumping devices resumes the scripted
  onboarding at the exact message — no state machine to serialize, no
  "continue where you left off" feature to build. The jump itself carries
  nothing sensitive: "Open in Eleven" / universal link → app signs in with
  the same identity (same Apple ID: zero ceremony) → vault pull → the space
  and the conversation are already there.
- **Reverse direction** (native → web) is rung 3 of the ladder: the web
  signs in with the identity anchor and an enrolled device approves it — or
  a QR from the app, exactly the add-device mechanics.
- **Identifier-less joiners** keep today's mechanics (fragment rides the
  universal link; post-join nudge) — handoff fidelity is one of the things
  an anchor *buys*, stated as such in the nudge copy.

## Invite links: pretty, and how short they can get

Today's link is `…/join/join#e1.<T>~<encoded name>~<brandingKey>` — and each
ugly part exists for a different reason, so they improve on different
schedules:

- **`/join/join` — pure accident.** The path label slot is cosmetic
  (`invite-redesign.md`) and every minter hardcodes it to `"join"`. Free to
  fix: a single `/invite` path, doubling as the format version (old
  `/join/join#e1.` links parse forever).
- **`~<name>` — in the fragment on purpose.** Member names are E2EE; a name
  in the *path* would hand it to the server (access logs included). So
  `…/invite/Paul/<secret>` as a default breaks the rule. The name can lead
  the fragment instead — `…/invite#Paul/<secret>` — which reads like a path
  (the `#` is the only tell) and stays server-blind. `/` is the right
  separator, not `.`: it's a legal, unescaped fragment character that
  browsers/linkifiers/QRs carry verbatim, and `encodeURIComponent` escapes
  `/` inside names (but leaves `.` alone), so the slots are collision-free
  by construction — a raw `/` can only be our delimiter. (Name-in-path could
  be offered as an explicit per-link "include my name in the address"
  opt-in — the space name of an unsealed instance is already public
  branding, so *that* variant leaks nothing — but the default stays blind.)
- **`~<brandingKey>` — the price of sealed instances.** On a sealed instance
  nothing is public, so the link must carry the key that unlocks the welcome
  card. Unsealed instances don't need it. Unavoidable where it applies.
- **`<T>` (22 chars) — load-bearing, for now.** T is not a ticket; it
  offline-wraps the group key (`wrapped = AES-GCM(groupKey, HKDF(T))` sits in
  the server's DB). A shorter T is brute-forceable *offline* by anyone who
  steals the DB — a 10-char secret falls to a GPU farm in days — which would
  break "compromise the server, get nothing". 128 bits (22 chars, re-encoded
  base58 so it at least *looks* less like line noise) is the floor **while
  invites carry the key offline**.
- **Redirects can't shorten the secret.** Browsers do carry a fragment
  through a redirect (that's how a short-*domain* bouncer could work), but a
  server can only put in a `Location` what it knows — and it must never know
  T. The secret travels in the link the person shares, full stop.

So there are two roads:

1. **Cosmetic redesign (no crypto change):**
   `https://xyz.11ch.at/invite#Paul/2vXk9QmR4pTnWb8zJcHe6f` — one path word,
   name up front, base58 secret, branding key as a third slot only where
   sealed (`#Paul/<T>/<brandingKey>`). Roughly half today's length, and
   honest about which half remains. Grammar notes: the name slot is always
   present (falling back to the space name) so a new link is never
   confusable with a legacy raw-T fragment; version detection is
   fragment-contains-`/` → this format, `e1.` prefix → current, else legacy.
2. **Genuinely short links = the parked PAKE phase** (`invite-redesign.md`
   Phase 2). A low-entropy secret is only safe in a *live* exchange
   (Magic-Wormhole style): the server relays an exchange it can't read, the
   short code authenticates it against MITM, and the key travels
   device-to-device — no offline-crackable blob, nothing a compromised
   server can claim for itself. The historical blocker was needing a member
   online during the join; **the sidecar bot dissolves it** — it's a member,
   it holds keys, it's always on, so bot-attended spaces get instant short
   joins (and unattended ones degrade to "waiting for Paul to let you in",
   which is respectable UX in its own right). This is also where invite
   links become *words* — `…/invite#Paul/coral-piano-42` — which is the
   least scary a secret can look.

## Email (and the successor slot)

Email is one implementation of the terminal identity anchor — **the slot is
deliberately abstract** because a stronger alternative is being designed
(Paul, 2026-07-16; unspecified here). Whatever fills the slot must provide:
a user-memorable claim ("this account is mine"), a reachable out-of-band
channel to complete a challenge, and a blind-indexable identifier.

If plain email fills it:

- **Blind index:** store `HMAC(pepper, normalize(email))` only. At recovery
  the user types their address; we hash, match, and send a code to what they
  typed. No plaintext address is ever stored. Normalization is lowercase
  only — plus-addressing and provider dot-games are respected, not stripped.
- **Honest limits, for the copy and the threat model:** email hashes are
  dictionary-reversible for anyone holding the pepper (tiny input space);
  the running server and the mail provider both see the plaintext address
  transiently at send time. The claim softens from "we can't spam what we
  don't have" to *"we only see your address the moment you use it, and never
  keep it."* Defensible; say it exactly like that.
- **Fully native-able:** a 6-digit code works in a plain text field — no
  WebAuthn sheet, no browser bounce, no provider roulette. The exact
  complaint that started this ("no way to enter a password") dissolves.
- **Costs:** outbound mail infrastructure (SES/Postmark, SPF/DKIM, bounces);
  the provider becomes a party who sees addresses and timing; per-address
  rate limits and disposable-domain policy become the abuse levers.

## The recovery passkey

**Decision (Paul, 2026-07-25): recovery is a passkey, never a passphrase or
a printed code.** The earlier paper-kit design (a client-generated PDF
wrapping the DEK under a printed code, riding the vault's passphrase-wrap
primitive #995–#997) is dead — that primitive was removed from the product
the same day. One kind of key everywhere; nothing to type, transcribe, or
find in a drawer.

- **Mechanically it's just another enrolment.** Home already wraps the DEK
  per enrolled credential, so "add a recovery passkey" is the existing
  add-a-passkey ceremony pointed at a *different home* for the credential: a
  cross-platform password manager (1Password, Bitwarden, Google Password
  Manager) or a hardware security key. No new crypto, no new server surface.
- **What paper used to buy — surviving a lost vendor account — a
  hardware key or cross-platform manager buys instead.** The offer's copy
  steers there: a second passkey parked in the *same* iCloud account as
  rung 2 adds nearly nothing; one on a YubiKey in a drawer, or in a manager
  that syncs everywhere, is the real ecosystem escape hatch.
- **Losing it is survivable and revocable.** A found hardware key is inert
  without its PIN, and the credential (plus its DEK wrap) can be removed
  from the account like any other — unlike a printed code, which could
  never be un-printed.
- **Framing:** never a sign-up speed bump — offered from settings and at
  space creation ("add another way back in"), in the same no-jargon voice as
  the rest (invariant 6: the word "passkey" stays out of the UI).
- **Managed members** need no kit of their own: their credentials live as
  entries in the guardian's vault (above), and the guardian's ladder is the
  redundancy.

## 🤖 Phrase sign-in

**Decision (Paul, 2026-11-05, signed off 2026-11-07): the 2026-07-25 "never
a passphrase" line above is reopened for one thing — a GENERATED word
phrase**, ported from Keymail's phrase sign-in. Never a user-chosen
passphrase: the words are drawn by the client from the EFF large list, and
typed words earn nothing (below). The mockups and their 13 decisions are the
spec of record (`docs/onboarding-flows/phrase/`). Why: a key saved in a
password manager without PRF (Bitwarden, LastPass, Windows Hello…) can
prove who you are but can't unlock — until now a dead end — and a phrase is
the last resort that survives losing every device and the platform account
at once.

**Two jobs, one secret.** A phrase is both a **door** (it signs in with
nothing else — "Use a secure phrase" in Other ways, and it may lead the card
as the last-used method like any door) and a **key** (an unlock on the
sealed card, shown only when the account has one). An account becomes
phrase-only only by removing its other ways in; there is no phrase sign-up.

**Crypto** (`home/web/static/phrase.js`; vectors
`home/test/phrase.vectors.json`, pinned by node and Go, and by the native apps):

    canonical = NFKC, lowercase, every run of whitespace/"-" → one "-", trimmed
    seed      = PBKDF2-HMAC-SHA256(canonical, salt "eleven-phrase-v1", 600 000, 32)
    lookup_id = HKDF-SHA256(seed, "", "eleven-phrase-lookup")   → names the account
    auth key  = Ed25519 seed HKDF(seed, "", "eleven-phrase-auth") → signs challenges
    KEK       = HKDF(seed, "", "eleven-phrase-kek")             → AES-GCM-256
    signed    = "eleven-phrase-auth-v1" 0x00 purpose 0x00 challenge(32) home-host

Every string is Eleven's own, so a Keymail phrase can never collide with an
Eleven one. The KEK wraps the existing vault DEK as one more keys-map entry,
`"phrase/v1": base64url(iv ‖ AES-GCM(KEK, rawDEK))` — a passkey wrap's
shape under a name nothing else can take — and its saved-on date rides
inside the encrypted object (`obj.phrase.added`). Every reader skips it and
every writer round-trips it (§ The device-held key's contract); a phrase
wrap can't be forged without the phrase, so a DEK it opens is trusted like a
passkey's.

**Server** (`home/phrase.go`): `phrase_logins(lookup_id, user_id, version,
pubkey)` in SQLite; `phrase/<lookupId>` pointer + `users/<uid>.phrase` on
S3. Begin/login mirror every other door (a link token + a ceremony proof,
so confirm, add-a-way and combine all work for a phrase-only account); one
401 for an unknown phrase and a wrong signature alike; a per-client-IP
brake (10 tries, then one per 6 s). Register and remove carry the re-sealed
vault and land atomically with the row (one SQLite transaction; a
crash-ordered sequence on S3 that never grants more than was there), under
the same If-Match rule as `PUT /api/blob`.

**Adding a phrase needs a fresh ceremony proof**, exactly like adding a
passkey or an anchor: a stolen link token must never become a permanent way
in that mints proofs. So "Make a phrase" opens straight to the card when
this tab signed in within the last couple of minutes (or just saved a key
in a password manager), and otherwise confirms it's you first. That is the
one place the build departs from the mockup G caption ("no extra Confirm
it's you step") — deliberately, for this reason.

**What the server learns — the new metadata:** per account with a phrase,
a lookup id and an Ed25519 public key, so it knows *that* an account has a
phrase (one bit, the price of decision 4's honest sealed card) and when it
was set. Never the phrase, the seed, the signing key or the KEK.

**The offline-guessing threat, stated plainly.** Whoever steals the
database can test phrase guesses against a lookup id (or public key)
without touching any vault — inherent to signing in with nothing but a
phrase, and the reason a per-user salt is impossible (a phrase-only person
has no username to fetch one by). What makes that hopeless is strength,
counted not estimated: each random word is a uniform draw from 7,776
(12.925 bits); a typed word earns nothing; keeping K of D drawn words costs
log₂C(D, K) for the choice. The floor is **74.7 bits** — six random words
kept of seven drawn — so typing over any one word of a fresh phrase still
passes, and below it "Use this phrase" stays off. Each guess also costs the
attacker one PBKDF2-600k; at roughly 15,000 guesses/s per high-end GPU and a
million phrase accounts sharing the salt, cracking *any one* account at the
floor is on the order of tens of thousands of GPU-years. Raising the cost
later is a new version (new salt, new entry name), never an edit. The same
arithmetic covers a **stolen link token**: its holder can download the
vault and test guesses against the `phrase/v1` wrap offline, at the same
PBKDF2 cost per guess and against the same 74.7-bit floor — so a phrase
adds no shortcut a stolen token didn't already have against the vault's
other wraps.

**The password-manager username** (decision 8, amended): the save step
files the phrase as "Eleven account · K7QX", not a bare "Eleven account".
Managers that key entries by username would otherwise let a second Eleven
account's phrase overwrite the first. The four-character tag is random,
made once per account and kept inside the encrypted vault
(`obj.accountTag`), so it identifies nothing outside the person's own
manager.

**Server truth for "has a phrase".** `GET /api/anchors` lists the phrase as
one `{kind: "phrase", id: "phrase"}` row (the lookup id stays server-side),
and Ways to unlock, the sealed card and the confirm step read that — not
the vault header — so removing always asks the server (a lookup id whose
wrap went missing still gets retired). Sign-in options leaves the row out
(decision 7: who you are vs what opens your spaces); `DELETE
/api/anchors/phrase/…` is refused, since removal must re-seal the vault.
On S3, removal shuts the door first (the doc loses the phrase, guard inside
the same CAS) and only then rewrites the vault: a phrase that still signs
in is never harmless — its login mints ceremony proofs, which authorise
destructive ops.

**What replacing doesn't do** (the UI says so): replacing stops the old
phrase signing in and removes its wrap, but the DEK underneath is unchanged
— an old phrase plus an old copy of the vault could still open it. Full
recovery from a leaked phrase is a DEK rotation (follow-up work, shared with
device removal). Removing a phrase follows the devices rule: only while
something else can still open the spaces, and never the account's last way
in.

## 🤖 Support lookup (when someone can't get back in)

When a member writes in locked out, the first question is which ways in
their account actually has. `GET /api/support/account/{code}`
(`home/supportlookup.go`) answers it for an operator, as counts and kinds
only: wraps in the vault header by kind (device, passkey, and how many of
those passkeys still exist, the phrase, newer kinds), sign-in methods by
kind, signed-in browsers and apps, and open approval requests. It also flags
the two dangerous shapes: **devices only** (no phrase, no live passkey) and
**nothing unlocks**. It never returns a wrap, an anchor id, an email, a
token or a device label. The vault header's key names are already plaintext
to home, so counting them gives the operator nothing home didn't hold.

The code is the member's account id, which their own `GET /api/anchors`
returns as `account`. The lookup is off unless home's env carries
`LCHAT_HOME_SUPPORT_KEY_SHA256`. Home keeps only the hash, and the key sits
in its own Bitwarden note. Operators use `./deploy/ops homesupport
configure|account <code>`, both own-terminal verbs.

## Control-plane recovery (why the owner can always re-admit)

The admin token is authorisation, not decryption — its hash lives in the
instance DB, and the cloud provisioner already knows which home account
created which space. So "recover control" is a service-layer capability
re-issue gated on the owner's identity anchor: verify the anchor, re-issue
the admin link, and the owner is back to roster management — able to
re-invite themselves and everyone else (rung 5). Self-hosters have the same
power through `/data` on their own box. No key material is involved at any
step, which is what makes this rung safe to gate on identity alone.

🤖 **The console can't cancel or re-send an invite for someone who has joined.**
A member who signed out everywhere has no devices, and the console used to list
them as an unused invite: "Remove" deleted them and their messages, and "Resend
link" signed them in without their key. Both now answer 409. An admin removes a
member from their profile in the app, which says `{"member": true}`. App
versions that say nothing still work: they sign in with a member's device token,
where the console uses the admin token (`fromConsole` in
`internal/messenger/people.go`). Letting a
joined member back in is their own saved list's job. An invite can still be
minted for them over the API, but only with their key locked inside it
(`wrapped`), as an add-device link has.

## App Store guideline 4.8

- An **own-account system** (email code, passkey) does not trigger 4.8 at
  all — same exemption we rely on today.
- **Sign in with Apple, offered alone, satisfies 4.8 by construction** — it
  *is* the privacy-respecting option the rule demands — and future-proofs
  the day a second provider (Google-as-attester) is ever added, because the
  compliant option is already present.
- The order therefore stays: SiwA and/or email first; other providers only
  ever as additional attesters, never the primary.

## Who sees what — the deltas

| Party | Sees (new, per class) |
|---|---|
| Apple | that a SiwA user signs in, and when |
| Mail provider | addresses + timing, at send time only (email class) |
| Home server | blind indexes; one extra wrapped copy of the DEK per anchor; 🤖 an opaque device tag per link token and revoked-token hashes (§ Removing a device); each approving device's push address — APNs token or Web Push endpoint (§ Approval pushes) |
| A guardian | everything their managed member can see (disclosed at creation) |
| A found hardware key | nothing without its PIN — and the credential is revocable from the account |
| 🤖 Home server, per phrase | a lookup id + an Ed25519 public key (so: that the account has a phrase, and since when) — a slow guess-checker for a database thief at the 74.7-bit floor, never a way to sign in or decrypt (§ Phrase sign-in) |
| A compromised home server | still nothing readable (invariant 4) |

## Phasing

Status per item as of 2026-07-22:

0. **Sweep (no model change):** the locked-space card gains its
   missing rungs — "Link from your iPhone" (add-device QR) and "Ask for a
   new invite" — and failure copy that never dead-ends at a ceremony sheet.
   The **cosmetic invite-link redesign** (`/invite#Name/<T>`) also rides
   here: no crypto change, old links parse forever. — **partially built**
   (2026-07-22): the Mac locked pane now carries both rungs (each opens the
   Add-from-link sheet with contextual guidance — the consume side of
   add-device links already worked) plus signed-in-but-still-locked
   feedback. Still open: a native mint/QR for add-device links (minting is
   web-only today), and no `/invite` route exists.
1. **SiwA + synced DEK** on iOS/Mac; web gains approve-from-phone.
   Identity-first onboarding lands with it — the vault becomes the handoff
   bus and web↔native jumps stop losing fidelity. — 🤖 **the web's
   device-held key is built** (2026-09-25, rung 1 for browsers), and
   **approve-from-another-device is built web↔web** (2026-10-03) and 🤖
   **natively** (PR `native-approve-device`: approve + consume on iOS and
   Mac, any mix with the web; 🤖 approval pushes in PR `approval-push`). **Partially shipped**
   otherwise:
   SiwA is live on web + both natives; the synced DEK is merged behind an
   off flag (#1144, device matrix owed). The web doors overshot the plan —
   Google/Microsoft/GitHub ship too; natively their server legs
   (`elevenmessenger://home-oidc`) are done and the client halves are open.
2. **Guardian-managed members + the recovery-passkey offer** (the family
   story; settings + creation). — **not built.**
3. **Owner anchoring at creation** — email or the successor anchor; the
   provisioner starts requiring/nudging it. — **not built** (creation from
   home is effectively anchored via the home session; a bare setup link
   still claims anonymously).
4. **Providers-as-attesters**, if ever. **Short/word-code invites** (the
   PAKE phase, bot-attended) slot in whenever they earn their build. —
   **not built.**

## Open decisions

- **The successor identity anchor** (Paul's design) — this doc holds the
  slot; email is the fallback filler.
- Anchor **required** at space creation vs **nudged** until attached.
- Synced DEK: default-on for SiwA accounts vs opt-in ("Keep me signed in on
  my other devices").
- What identity-only recovery may show before a key anchor confirms:
  recommendation **nothing** — the space list is metadata worth the same
  protection, so rungs 3–5 reveal it only after approval/passkey/re-invite.
- Invite links: whether "include my name in the address" (name-in-path)
  is offered as an explicit opt-in, or names stay fragment-only always.
- When the PAKE short-invite phase earns its build — and whether the
  sidecar bot is a *sufficient* counterparty for unattended spaces or the
  flow always needs a human approval option too.
