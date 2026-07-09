# 🤖 eleven — the command-line client

`eleven` is Eleven Messenger in your terminal: a full E2EE member, not a
gateway or a bot. It joins with the same invite links every device uses, holds
its private key in a local file, and encrypts/decrypts everything itself — the
server sees exactly what it sees from any other device: ciphertext.

It's a separate small binary (like `push/` and `home/`): members install the
client, operators install the server.

```sh
go build -o eleven ./eleven
```

## Joining

```sh
eleven join                      # prompts for an invite link (and your name)
eleven join --name "Paul" 'https://yourspace.11ch.at/join/…#…'
```

All three link shapes work:

- **A fresh invite** makes you a new member with a new keypair.
- **A friend's invite link** (the kind that opens a DM with them) joins you
  *and* unlocks that chat — the DM key is re-wrapped to your new keypair
  locally during the claim.
- **An add-device link** (from your own account) signs the terminal in as
  *you*: the link carries your keypair in its `#fragment`, so the terminal
  becomes another of your devices and can read everything your others can.

Your identity lands in `~/.eleven/session.json` (0600) — override with
`-session` or `ELEVEN_SESSION`. That file **is** your private key: anyone who
reads it can read your chats. Deleting it signs the terminal out (and, if it
was your only device, loses those keys for good — same as any device).

Two honest gaps on a *fresh* join, both inherent to how keys travel: your
roster name waits for the instance key, which another member's device grants
once it's online (`eleven` retries the publish on every run until it lands —
your messages carry your name regardless), and chats appear only once someone
DMs you or adds you to a group. Joining a space where Eleven runs, the
welcome DM shows up on its own.

## Talking

```sh
eleven chats                     # your chats: name, kind, last line
eleven chat                      # open your most recent chat
eleven chat kitchen              # …or match one by name (case-insensitive)
eleven send eleven "what's the weather like for Saturday?"
git log --oneline -5 | eleven send eleven   # pipe stdin as the message
```

`eleven chat` is a live loop: incoming messages print as they arrive over the
WebSocket, and anything you type sends on Enter (Ctrl-C or Ctrl-D leaves).
DMing one of the space's bots this way is Claude-in-your-terminal over your
own E2EE infrastructure — the bot can't tell the terminal from the app.

## What v1 deliberately leaves out

Rendered messages are new chat lines (plus `/me`-style action lines and a
"[n button(s)]" note on messages carrying chips). Not yet rendered: edits,
deletions, reactions, typing indicators, attachments, link previews — and
there's no thread creation from the CLI (start chats in the app). Incoming
lines also interleave with whatever you're typing, classic-IRC style; a
proper composer line is a follow-up.

## How it's built

`internal/client` is the E2EE member client layer — join/claim
(`join.go`, mirroring `web/static/join.js` headlessly), the WebSocket
transport with thread-key unwrap, cursor-gated delivery and reconnect
(`client.go`, the transport half of `internal/bot`'s runtime with the bot
policy left out), and the invite-link parser (`invite.go`, mirroring
`web/static/invite.js`). The bot sidecar still carries its own copy of the
transport; moving it onto `internal/client` is the planned follow-up, so the
two can't drift. Session files are byte-compatible across the CLI, the Go bot,
and the Node sidecar.

E2E coverage lives in `eleven_client_test.go` (root package, against the real
router): all three join paths, name decryption, live delivery, and both-ways
sends.
