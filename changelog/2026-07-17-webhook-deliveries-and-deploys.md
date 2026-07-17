🤖 **See what your webhooks actually sent, and build apps that react to them.**

Admins can now open **Webhooks** (`/webhooks`), hit **View events** on any
webhook, and watch its deliveries stream in live — when each arrived, what came
in, and the exact body the service sent. It's the fastest way to answer "did
that thing even fire?". Deliveries are end-to-end encrypted like everything
else, so you'll see them for any chat you're in; a webhook pointed at a chat you
haven't joined will say so rather than look empty.

Two starter apps show what you can build on top:

- **Deploys** — add it to a group chat (⋮ → Apps), point a `deploys` webhook at
  that same chat, and it keeps a live board of your builds. It stays quiet in the
  conversation on purpose — the board updates itself; it doesn't spam the chat.
- **Status** — type `/status` to pull up a space-wide board of every service a
  `status` webhook reports on, green/amber/red at a glance, shared by everyone.

The one rule to know: an app only ever sees the chat it lives in, so point the
webhook at the *same* place — a specific chat for Deploys, the whole space for
Status.
