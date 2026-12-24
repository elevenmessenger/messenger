// 🤖 deeplinks.js: what the address asked for when the chat page opened, and
// going there. It all rides in the #fragment, so the server never sees it.
import { session } from "/static/shellstate.js";
import { jumpToMessage } from "/static/searchui.js";

// The thread id from a deep-link fragment (#thread=<id>), or null. Kept in the
// fragment (not a query) so it never reaches the server — see sw.js.
export function initialThreadId() {
  const m = /(?:^|[#&])thread=([^&]+)/.exec(location.hash || "");
  return m ? decodeURIComponent(m[1]) : null;
}

// The opaque message-link token from a "Copy link" permalink fragment
// (#l=<token>) — issue #893. Whether we arrived directly or via an
// https://11ch.at/l/<host> redirect, the fragment survives (redirects with no
// fragment of their own reattach the original), so this is the one landing
// spot for both. Kept in the fragment for the same reason as #thread=: never
// sent to this server, let alone 11ch.at's.
function initialMessageLinkToken() {
  const m = /(?:^|[#&])l=([^&]+)/.exec(location.hash || "");
  return m ? decodeURIComponent(m[1]) : null;
}

// Consumes a pending #l= permalink fragment, if any: resolves the token via
// this instance's own server (the only place that holds the key to open it —
// internal/messenger/links.go) and jumps to the message. The resolve call itself enforces CURRENT
// thread membership, so a stale link a since-removed member held onto simply
// stops working — nothing here trusts the fragment's contents on faith.
export async function openInitialMessageLink() {
  const tok = initialMessageLinkToken();
  if (!tok) return;
  history.replaceState(null, "", location.pathname + location.search); // consume it, like #thread=
  try {
    const r = await fetch(`/api/resolve-link?token=${encodeURIComponent(session.token)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: tok }),
    });
    if (!r.ok) return;
    const { thread_id, message_id } = await r.json();
    if (thread_id && message_id) await jumpToMessage(thread_id, message_id, { loading: true });
  } catch {
    // Offline / server unreachable: the app still opens normally, just without
    // the jump — same graceful degradation as a broken #thread= deep link.
  }
}
