// 🤖 adminnotes.js: release notes, posted into Admin's chat: which ones, and only
// once. On the web, adminchat.js decides when. In the iPhone and Mac apps, the
// settings panel does it when it's drawn (adminpanel.js), and AdminNotes.swift
// when the chat opens first.
import { setupBridge } from "./apps.js";
import { changelogParagraphs } from "./format.js";

// ── Release notes → the Chat view ─────────────────────────────────────────
// In place of the retired Announcer bot, the Admin app POSTS each new release
// note into this thread as an ordinary encrypted event; chatMessage projects it
// as a bubble from "Admin", so updates read as a conversation — the same
// one-log-two-views model as To-do, with the chat side read-only (chatReadOnly).
// State is just the ids already posted; the first-ever run baselines silently
// (records everything current, posts nothing) so a new admin isn't greeted by
// the whole backlog — exactly the Announcer's first-tick behaviour.
//
// Runs once per thread per page load. An emit on a closed socket returns false,
// and right after a reload this often runs BEFORE the WebSocket is up. Nothing
// may come along later to run it again, so a failed send can't wait for that: it
// retries here, briefly, re-reading state each attempt. `posted` guards the
// same pass re-sending an entry whose echo hasn't folded back yet.
const announcedFor = new Set();
const posted = new Set(); // this page's own, until the echo folds
let tapped = noteInAddress();
let last = Promise.resolve();

// noteInAddress: the note a tapped "What's new" notification was about, when
// the tap opened this page (sw.js).
export function noteInAddress() {
  const m = /(?:^|[#&])notes=([^&]+)/.exec((typeof location !== "undefined" && location.hash) || "");
  return m ? decodeURIComponent(m[1]) : "";
}

// noteTapped: the same, for a page that was already open. It looks again even
// if it has before: the space has just updated underneath it.
export function noteTapped(id) {
  tapped = id;
  announcedFor.clear();
}

// notesToPost: what goes into the stream. The first run marks everything as
// seen and posts nothing. A note someone tapped, and any after it, always has
// to be there to read, so those aren't skipped, or are posted after all.
// Shared cases with the iPhone app: test/event-vectors/admin.json.
export function notesToPost(ids, { seen = [], skipped = [] } = {}, from = "") {
  const at = ids.indexOf(from);
  const wanted = at < 0 ? [] : ids.slice(at);
  if (!seen.length) return { baseline: ids.filter((id) => !wanted.includes(id)), post: wanted };
  return { baseline: [], post: ids.filter((id) => !seen.includes(id) || (wanted.includes(id) && skipped.includes(id))) };
}

// announceAgain looks even if it has before, for a chat whose state was read just
// now (adminchat.js). True when there was nothing left to post: one that has just
// been sent can still be lost, if the page is left in the same moment. isWaiting:
// a notification was tapped, and its note may not be there yet.
export const isWaiting = () => !!tapped;
export async function announceAgain(ctx) {
  const note = tapped;
  announcedFor.delete(ctx.threadId);
  const nothing = await announceNew(ctx);
  if (nothing && tapped === note) tapped = "";
  return !!nothing;
}

// One pass at a time, so two can't post the same note.
export function announceNew(ctx) {
  if (announcedFor.has(ctx.threadId)) return last;
  announcedFor.add(ctx.threadId);
  return (last = last.then(() => post(ctx)).catch(() => { announcedFor.delete(ctx.threadId); }));
}

async function post(ctx) {
  const bridge = setupBridge();
  if (!bridge || !bridge.changelog) return;
  const entries = (await bridge.changelog()).filter((e) => e.id); // oldest-first, [] on failure
  if (!entries.length) return;
  for (let attempt = 0; attempt < 15; attempt++) {
    if (attempt) await new Promise((r) => setTimeout(r, 2000));
    // getState() is undefined until the thread's FIRST event folds — and on a
    // brand-new Admin thread the baseline we're about to post IS that first
    // event, so guard the empty store.
    const todo = notesToPost(entries.map((e) => e.id), ctx.getState() || {}, tapped);
    if (!attempt && !todo.baseline.length && !todo.post.length) return true;
    if (todo.baseline.length && !posted.has(ctx.threadId)) {
      if (!(await ctx.emit({ type: "admin.baseline", ids: todo.baseline }))) continue;
      posted.add(ctx.threadId);
    }
    let unsent = false;
    for (const e of entries) {
      const mark = ctx.threadId + " " + e.id;
      if (posted.has(mark) || !todo.post.includes(e.id)) continue;
      const text = changelogParagraphs(e.text).join("\n\n");
      if (!text) continue;
      if (await ctx.emit({ type: "admin.note", id: e.id, text })) posted.add(mark);
      else {
        unsent = true;
        break;
      }
    }
    if (!unsent) return;
  }
  announcedFor.delete(ctx.threadId); // still unsent after ~30s — a later render retries
}
