// 🤖 deeplinks.js: what the address asked for when the chat page opened, and
// going there. It all rides in the #fragment, so the server never sees it.
import { session, activeId, appThreadView } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";
import { jumpToMessage } from "/static/searchui.js";
import { noteInAddress, noteTapped } from "/static/adminnotes.js";
import { closeAdmin, openAdmin } from "/static/adminway.js";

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

// 🤖 listenForTaps: a notification tapped while a tab is already open. The
// service worker can't navigate a live page, so it tells us what to open.
export function listenForTaps() {
  if (!navigator.serviceWorker) return;
  navigator.serviceWorker.addEventListener("message", ({ data }) => {
    if (!data) return;
    if (data.type === "open-thread" && data.thread) verbs.openThreadById(data.thread);
    if (data.type === "open-notes") openNotes(data.note);
    if (data.type === "open-admin") openAdmin(data.topic);
  });
}

// 🤖 A tapped "What's new" notification: Admin's Chat view, where the notes
// are, with the one it was about in it. The service worker tells a page that's
// already open, or puts it in the address of a new one.
export async function openNotes(id) {
  const thread = verbs.isAdmin() && (await verbs.resolveAppThread("admin"));
  if (!thread) return;
  closeAdmin();
  noteTapped(id);
  forgetTap();
  appThreadView[thread] = "chat";
  await verbs.openInView(thread);
  document.getElementById("tt").classList.add("show-thread");
  verbs.renderActiveSurfaces();
  tappedThread = thread;
}

export async function openInitialNotes() {
  const id = noteInAddress();
  if (!id) return;
  history.replaceState(null, "", location.pathname + location.search);
  await openNotes(id);
}

// The tap chose the view for that visit only. Opened any other way, Admin
// comes up on its settings, even when it's the chat already open.
let tappedThread = null;
export function forgetTap(opening) {
  const id = tappedThread;
  tappedThread = null;
  if (!id) return;
  delete appThreadView[id];
  if (id === opening && id === activeId) verbs.openInView(id);
}
