// 🤖 adminchat.js: what's new, in Admin's chat on the web. The page puts it there
// by itself when it starts, so it's there before anyone looks, and again when the
// chat is opened or a "What's new" notification is tapped (deeplinks.js). The chat
// needn't be open, so what it has already is read over the network.
import { appByName, emitAppEvent } from "/static/apps.js";
import { announceAgain, isWaiting } from "/static/adminnotes.js";
import { decrypt } from "/static/crypto.js";
import { myUserId, session, threadKeys } from "/static/shellstate.js";

// notesInChat posts what's missing from Admin's chat. There's only something to do
// if the space has been updated since this browser last did it, or a notification
// was tapped. Throws when the chat can't be read: the next time, then. One at a
// time: the page starting and the chat opening can both ask at once, and the
// second has to see what the first one posted.
let last = Promise.resolve();
export const notesInChat = (threadId) => (last = last.catch(() => {}).then(() => post(threadId)));

async function post(threadId) {
  if (!threadId || !threadKeys[threadId]) return;
  const mark = "lchat_admin_notes", version = await build(), now = version && myUserId + " " + version;
  if (now && !isWaiting() && localStorage.getItem(mark) === now) return;
  const state = await readState(threadId);
  const nothing = await announceAgain({ threadId, getState: () => state, emit: (e) => emitAppEvent(threadId, e) });
  if (nothing && now) localStorage.setItem(mark, now);
}

async function build() {
  const r = await fetch("/api/version", { cache: "no-store" }).catch(() => null);
  return r && r.ok ? (await r.text()).trim() : "";
}

// What has been posted, from the messages themselves: all of them, since a note
// from long ago mustn't be posted again.
async function readState(threadId) {
  const admin = appByName("admin"), events = [];
  for (let before = 0; ; ) {
    const r = await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}&limit=200${before ? "&before=" + before : ""}`);
    if (!r.ok) throw new Error("messages: " + r.status);
    const { messages = [] } = await r.json();
    events.unshift(...messages);
    if (messages.length < 200) break;
    before = messages[0].id;
  }
  let state = admin.initialState();
  for (const m of events) {
    const e = await decrypt(threadKeys[threadId], m.blob).catch(() => null);
    if (e && admin.events[e.type]) state = admin.events[e.type](state, e);
  }
  return state;
}
