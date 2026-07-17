🤖 **See what your webhooks actually sent, and let a chat react to them.**

Admins can now open **Webhooks** (`/webhooks`), hit **View events** on any
webhook, and read its most recent deliveries — when each arrived, what came in,
and the exact body the service sent. It's the fastest way to answer "did that
thing even fire?". Deliveries are end-to-end encrypted like everything else, so
you'll see them for any chat you're in; a webhook pointed at a chat you've not
joined will say so rather than look empty.

New too: **Deploys**, a small app you can add to any group chat (⋮ → Apps). Point
a webhook's namespace at `deploys` and that same chat, and your builds report
themselves — a quiet line when one goes green, and a message that's hard to miss
when one goes red.

One thing worth knowing when you set this up: an app only ever sees the chat it
lives in. So point the webhook at the *same* chat you added the app to. Pick the
whole space instead when you just want a log everyone can read.
