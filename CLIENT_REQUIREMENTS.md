# Client requirements

This document is the **cross-client contract for lchat's UX**. lchat has more
than one client — the web app (`web/`, the reference implementation) and the
native SwiftUI client for iOS / macOS (`ios/`) — and more may follow. They must
*feel like the same product*: the same gestures, the same message layout, the
same timestamp rules, the same reaction set.

This file describes the **observable behaviour every client is expected to
match**, plus the concrete parameters (thresholds, formats, limits) that are
part of that behaviour. It is not a code tour — it says *what* a client must do,
not *how* the web client happens to do it.

## How to keep this document current

- **When you add or change user-facing behaviour in any client, reflect it
  here.** A feature isn't "done" until either every client has it or this doc
  records the gap.
- **Default new behaviour to Universal.** Something is platform-specific *only*
  when a user has confirmed it should be — e.g. a gesture that depends on the
  input device (touch vs. mouse), or an affordance that only makes sense on one
  platform (PWA "Add to Home Screen"). Incompleteness is **not** a platform
  carve-out: if iOS lacks something web has, that's a *gap to close*, and the
  Universal requirement still stands.
- The web client (`web/static/chat.js`, `format.js`, `ui.js`) on the **`main`
  branch** is the **reference** where two clients disagree and neither has been
  blessed as correct. This document tracks `main`, not work-in-progress branches.

Each requirement is tagged:

- **[Universal]** — every client must implement this behaviour.
- **[Platform: …]** — confirmed to apply only to the listed platform(s), with the
  reason. A client outside that set is free to do the platform-appropriate
  equivalent (and should record it here).

> **In flight.** A separator-based timestamp redesign (centered day/time
> separators between bursts, replacing the per-message collapse model in §3) is
> being explored on a branch. Whoever lands it must rewrite §3.

---

## 1. Message display

- **[Universal] One shared feed.** A single chronological feed of all messages —
  no channels, no threads-as-separate-views. Replies stay inline (see §5).
- **[Universal] Sent vs. received sides.** A message authored by the local user
  ("me") is visually distinct from others ("them") — the web client aligns *me*
  to one side and *them* to the other, iMessage-style. The local user is
  identified by **screen name match** (`payload.name === session.name`), not by
  any server-side identity.
- **[Universal] Sender name on received messages only.** Show the sender's screen
  name above/with a *received* message; never label the local user's own
  messages with their name.
- **[Universal] Bubbles.** Text renders in a bubble. Bubbles are generously wide
  (recent work widened them deliberately) and wrap long text rather than
  truncating.
- **[Universal] Text is rendered safely.** Message text is treated as untrusted:
  build text nodes, never inject markup. URLs in text become links (see §9), but
  nothing else in a message body is ever interpreted as markup/HTML.
- **[Universal] A message may contain text, attachments, or both.** Render text
  bubble first, then attachments, then (if the text has a link) a link preview.
  A message's content is rebuilt from its decrypted payload, so an edit (§6) can
  replace the text in place while preserving reactions and reply links.
- There is **no avatar / per-user color** system today. If one is added, add it
  here and roll it out to every client.

## 2. Message ordering, history & live updates

- **[Universal] Load the most recent page on open, then stream live.** On launch
  a client fetches the **last 100** messages (one page) and renders them
  oldest→newest, then subscribes for live messages. The initial scroll jumps
  straight to the bottom **instantly** (no animation).
- **[Universal] Paginate older history on scroll-up.** When the user scrolls near
  the top, load the previous page (cursor: everything before the oldest loaded
  id) and prepend it **while preserving scroll position** (don't jump the user).
  Stop when a short page comes back (no more history).
- **[Universal] Loading indicator only if slow.** Show a loading spinner during
  the initial load/decrypt **only if it takes longer than ~500 ms** — fast loads
  show nothing.
- **[Universal] Deduplicate by message id.** Never render the same message id
  twice (history + live + gap-fill can overlap).
- **[Universal] Gap-fill on reconnect.** After a dropped connection, fetch
  everything with id greater than the last seen id and render the missed
  messages — looping by page in case the gap exceeds one page. Re-pin to the
  bottom afterward only if the user was already there.
- **[Universal] Tolerate undecryptable messages.** If a message blob can't be
  decrypted (wrong key / corrupt), skip it silently — never crash, never show
  ciphertext.
- **[Universal] Resilient connection with quiet reconnect.** Keep the live
  connection alive with a periodic keepalive (~25 s) and auto-reconnect (~1.5 s
  backoff). Do **not** flash a "Reconnecting…" indicator on brief blips — only
  surface it once an outage has persisted (~2.5 s).

## 3. Timestamps

- **[Universal] Per-message time, with repeats collapsed.** Each message has a
  time line (locale-aware short time — hour + 2-digit minute, e.g. `9:41 AM`). To
  avoid a wall of identical stamps, **collapse a run of messages from the same
  sender within the same minute**: only the **last** message of such a run shows
  its time; the earlier ones hide theirs. A message always shows its time when
  the next message is from a different sender or a different minute.
- **[Universal] Edited messages always show their time line.** So the "Edited ·"
  marker (§6) stays visible even mid-run.
- **[Universal] "Edited" marker.** An edited message prefixes its time line with
  `Edited · ` (e.g. `Edited · 9:43 AM`).
- **[Universal] Locale formatting.** Use the platform's locale time formatting;
  do not hard-code AM/PM or 24-hour.

> See the "In flight" note above — a separator/day-label redesign may replace
> this section.

## 4. Emoji reactions

- **[Universal] Fixed reaction set.** Exactly these six, in this order:
  👍 ❤️ 😂 😮 😢 🎉. This set matches the server allowlist — clients must not
  offer reactions the server will reject.
- **[Universal] Message menu / picker.** A long-press-style gesture on a message
  opens a small menu showing the six reactions plus contextual actions — **Reply**
  (always) and **Edit** (only on your own, still-editable messages; see §6).
- **[Universal] Toggle semantics.** Tapping a reaction you've already applied
  removes it; tapping a new one adds it. A user has at most one of each emoji.
- **[Universal] Optimistic then authoritative.** Update the local reaction state
  immediately on tap, send the change, and reconcile to the server's
  authoritative counts when they broadcast back.
- **[Universal] Reaction chips.** Below a message, show a chip per reacted emoji
  with its count (`👍 3`). Chips the local user contributed to are visually
  highlighted ("mine"). Tapping a chip toggles that reaction. A chip with count 0
  disappears.
- **[Platform: touch] Open the menu with a double-tap.** Two taps within ~320 ms
  near the same spot open the menu. Long-press is left free for native text
  selection / copy.
- **[Platform: pointer/desktop] Open the menu with a press-and-hold (~450 ms).**
  Press-and-hold doesn't clash with drag-to-select. The click that ends a
  long-press is swallowed so it doesn't also open a link or the lightbox.

## 5. Replying to messages

- **[Universal] Replies are inline quoted threads (iMessage-style).** A reply
  carries a quote of its parent: the parent's sender name and a short text
  snippet, shown above the reply body.
- **[Universal] Reply link travels inside the encrypted payload.** The parent id,
  name, and snippet are part of the encrypted message — the server never learns
  thread structure. Clients reconstruct threading from decrypted payloads.
- **[Universal] Reply snippet rules.** Collapse whitespace and truncate to ~140
  chars with an ellipsis. For a text-less message, fall back to a label for its
  first attachment: `📷 Photo` for an image, otherwise `📎 <filename>`. The
  snippet is **frozen at reply time** — editing the parent later does not rewrite
  existing quotes.
- **[Universal] Tap a quote to jump to the original.** Tapping the quote
  smooth-scrolls to the parent and briefly **flashes** it. No-op if the parent has
  scrolled out of loaded history.
- **[Universal] "N Replies" tag.** A message that has replies shows a tappable
  "1 Reply" / "N Replies" tag; tapping it jumps to the first reply.
- **[Universal] Reply action lives in the message menu** (§4), so reply is
  reachable from the same gesture as reactions.
- **[Universal] Compose-reply banner.** Starting a reply shows a cancelable banner
  above the composer ("Replying to <name>" + the snippet) with a close/×. Sending
  or canceling clears it.
- **[Universal] Don't yank scroll when replying.** Starting a reply keeps you
  pinned to the bottom only if you were already there; if you scrolled up to reply
  to an older message, don't snap you back down.
- **[Platform: pointer/desktop] Hover reply icon.** On hover, reveal a reply icon
  beside the bubble for discoverability without the press-and-hold. It must not
  shift the bubble when it appears. Touch clients rely on the double-tap menu
  instead.

## 6. Editing messages

- **[Universal] You can edit your own messages for 15 minutes after sending.**
  After the window lapses, the message is permanent.
- **[Universal] The server is the real gate; client UI is cosmetic.** The server
  enforces authorship and the 15-minute window without seeing plaintext (it
  checks an author hash and the original timestamp). A client must **re-check the
  window at send time** and, if it has lapsed mid-edit, tell the user (e.g. a
  toast "Too late to edit this message") and **keep the draft** — never silently
  drop a rejected edit.
- **[Universal] The edit affordance appears only when editing is possible** — on
  your own messages, only while still in the window — and **disappears the moment
  the window lapses.** It lives in the message menu (§4) as an **Edit** action.
- **[Universal] Editing flow.** Choosing Edit loads the message's text into the
  composer with a cancelable **"Editing message"** banner. Sending re-encrypts the
  original payload with the new text and emits an edit; the change applies from
  the broadcast echo (same flow as sending), and the message is marked
  **"Edited · <time>"**. Editing and replying are **mutually exclusive** —
  starting one cancels the other.
- **[Universal] Text-only, v1.** Editing changes the text only; it cannot blank a
  message and does not add/replace attachments. Reactions and reply links are
  preserved across an edit.
- **[Universal] Edits are not pushed.** An edit must not generate a notification.
- **[Platform: pointer/desktop] Hover edit (pencil) icon.** Mirrors the hover
  reply icon (§5) — shown beside the bubble on hover, only on your own
  still-editable messages, and removed when the window lapses.

## 6b. Deleting messages

- **Not supported in any client today.** If deletion is added, design it for all
  clients here first — including how a "deleted" tombstone renders and how it
  propagates under E2E encryption.

## 7. Composer & sending

- **[Universal] Multiline composer that autosizes.** A single-line composer that
  grows with content up to a cap (~140 px) and shrinks back. Placeholder text:
  **"Message"**.
- **[Universal] Send button appears only when there's something to send.** Hide
  the send affordance when the input is empty and no attachment is staged; show it
  otherwise.
- **[Universal] Sending clears state.** On send: clear the text, the staged
  attachment, and any reply/edit banner, and reset the composer height.
- **[Universal] Don't send into a dead connection.** If the live connection isn't
  open, sending is a no-op (the message isn't silently lost to a queue that
  drops).
- **[Platform: pointer/desktop] Enter sends, Shift+Enter = newline.**
- **[Platform: touch] Enter = newline; the on-screen send button sends.** (This is
  the `shouldSend` split: send-on-Enter only when the pointer is *not* coarse.)

## 8. Attachments

- **[Universal] One attachment staged per message.** Pick/drop/paste stages a
  single file, which uploads immediately (encrypted) and shows a removable preview
  chip; the actual send attaches it.
- **[Universal] Everything is encrypted client-side.** Files are encrypted before
  upload; the filename, MIME type, and dimensions ride **inside** the encrypted
  message payload, never as server metadata. The server only stores ciphertext
  blobs.
- **[Universal] 10 MB upload cap.** Reject files over 10 MB with a clear error
  (kept in step with the server's limit).
- **[Universal] Downscale images client-side before upload.** Cap the long edge at
  **2048 px** and re-encode (PNG stays PNG, otherwise JPEG ~0.85 quality).
  Re-encoding also strips EXIF/GPS — a privacy requirement, since there is no
  server-side image proxy. Skip animated GIFs so they keep animating. Small images
  (already ≤2048 px and ≤~1.5 MB) may be sent unchanged for best quality.
- **[Universal] Inline image rendering.** Images render inline (decrypted
  locally), reserving their aspect ratio so the feed doesn't jump as they load.
  Tapping an image opens a full-screen viewer/lightbox (closeable by tap, a close
  button, or Escape) that reuses the already-decrypted image — no re-fetch.
- **[Universal] Non-image attachments are download chips.** Show
  `📎 <name> · <size>`; activating it decrypts and saves/opens the file.
- **[Universal] Human-readable sizes.** Format bytes as `B` / `KB` / `MB` / `GB`
  (one decimal under 10 of a unit, else rounded).
- **[Platform: pointer/desktop] Drag-and-drop & paste.** Dragging a file over the
  chat shows a drop overlay ("Drop a photo to send"); pasting an image from the
  clipboard stages it. Touch clients use the picker. (The native iOS/macOS client
  also supports drag-and-drop where the platform offers it.)

## 9. Link previews (unfurls)

- **[Universal] Preview the first link in a message.** If a message's text
  contains a link, request an OpenGraph preview for the **first** link and, if one
  comes back with a title or image, render a card (image, title, description,
  hostname with `www.` stripped). The card links out, opening externally.
- **[Universal] Link detection is deliberately narrow.** Only `http(s)://` URLs
  and bare `www.` hosts linkify; schemes like `javascript:` / `mailto:` never
  become links. Trailing sentence punctuation is trimmed off the link.
- This is the **one place the server sees a URL** (it fetches the page to build
  the card). That trade-off is accepted and documented in `CLAUDE.md`; clients
  should route unfurl requests through the server's token-gated endpoint rather
  than fetching pages themselves.

## 10. Scroll behaviour

- **[Universal] Stick to bottom, but don't fight the user.** Auto-scroll to the
  newest message when the user is already at (or near, ~80 px of) the bottom, and
  always after sending your own message. If the user has scrolled up to read
  history, a new incoming message must **not** yank them down.
- **[Universal] Late-loading content keeps the bottom pinned.** When an inline
  image or link-preview finishes loading and the user was at the bottom, re-pin to
  the bottom so the new height doesn't leave a gap.
- **[Universal] Preserve position when prepending history** (§2) — paging in older
  messages must not move what the user is reading.

## 11. Notifications & unread

- **[Universal] Suppress notifications you don't need.** Don't notify for the
  user's **own** messages, and don't notify for messages that arrive while the app
  is **open/active**. (The web client does the latter via a `lastActiveAt`
  heartbeat the service worker checks; native clients use the OS foreground state.
  The behaviour — no buzz while you're watching live — is the requirement.)
- **[Universal] Edits and reactions do not notify** — only new messages do (plus
  the explicit admin test below).
- **[Universal] An explicit "test" notification always shows.** (Admin test push.)
- **[Platform: web/PWA] Push onboarding & recovery.** Web prompts to enable
  notifications after joining, must request permission *inside* the user gesture,
  and offers in-menu recovery instructions when notifications are blocked or when
  the PWA hasn't been added to the Home Screen. Native clients use the OS
  permission flow; the *intent* (offer notifications, handle the denied state
  gracefully) is universal.
- **[Platform: web/iOS-Safari] Add to Home Screen onboarding.** An install step so
  the PWA can receive push at all. Native apps don't need it.

## 12. Identity & join flow

- **[Universal] No accounts — a screen name + an invite link.** Identity is just a
  self-chosen screen name (max 32 chars). There are no logins or passwords.
- **[Universal] The link carries the key in its fragment.** An invite is
  `…/join/<token>#k=<key>`; the key lives in the URL fragment and is **never** sent
  to the server. Joining validates the key (must be a usable AES-GCM key) and the
  invite (active / not revoked) before storing a session of `{token, key, name}`
  locally.
- **[Universal] Pre-fill the screen name from the invite label** when the user
  hasn't typed one.
- **[Universal] Change screen name / leave.** Users can change their screen name
  (applies to future messages) and leave the chat on a device (clears the local
  session; rejoining needs the link again).
- **[Universal] Clear, specific join errors.** Distinguish malformed key,
  invalid/missing link, revoked invite ("turned off"), and server-unreachable.
- **[Universal] Invite QR codes are generated client-side.** An invite can be
  shared as a QR for joining in person, and the QR encodes the **full link
  including the `#k=` key fragment**. Because the key must never reach a server or
  third-party QR service, any client that *renders* an invite QR must encode it
  locally; scanning one is just another way to open the join link. (Today the
  admin console generates these.)
- **[Platform: web]** Because an installed PWA can't carry a `#fragment` through
  navigation, web also accepts the invite link **pasted as text**. Native clients
  receive the link via the platform's normal link-open path.

## 13. Settings menu

- **[Universal] A per-client settings affordance** exposing at least: who you're
  signed in as, the notifications toggle/state, change screen name, and leave
  chat. (Web also has a manual "Refresh".) The set of actions is universal; the
  presentation (kebab menu, titlebar, sheet) is per-platform.

---

## Things that are *not* required (current deliberate absences)

Listed so a client doesn't invent them divergently. If any is added, design it
across clients and document it above.

- No message **deleting** (§6b). (Editing *is* supported — see §6.)
- No **typing indicators**, **read receipts**, or **presence/online** status.
- No **avatars** or per-user **colors**.
- No **multiple rooms/channels** — one shared feed per instance.
- No **search** within the feed.
- No **threaded sub-conversations** beyond the inline reply quote (§5).
