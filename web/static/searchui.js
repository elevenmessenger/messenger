// Message search (#586) — the search box's index wiring, result list, deep
// back-fill walk, and jump-to-message. The SearchIndex itself lives in
// search.js; the local store feeds it. Extracted verbatim from shell.js —
// state via shellstate.js; navigation to a result's thread is the injected
// openThread hook (the one shell behaviour this needs).
import { SearchIndex, snippetFor } from "/static/search.js";
import { allMessages as storeAllMessages, getBackfillMark as storeBackfillMark, runBackfill as storeRunBackfill } from "/static/store.js";
import { decrypt } from "/static/crypto.js";
import { scrollToMessage } from "/static/apps/chat.js";
import { session, threads, threadKeys, myUserId, threadName } from "/static/shellstate.js";
import { relTime } from "/static/format.js";

// The three shell behaviours search rides: navigation into a result's thread,
// the chat-thread predicate, and scroll-back paging for the deep walk.
let openThreadFn = () => {};
let chatAppFor = () => null;
let chatAppLoadOlder = async () => {};
export function wireSearch(deps) {
  ({ openThread: openThreadFn, chatAppFor, chatAppLoadOlder } = deps);
}

// ---- message search (#586) -------------------------------------------------
// Search over the local store: rows decrypt lazily into an in-MEMORY index
// (search.js — never written anywhere), then queries are instant scans.
// Everything is local; the query never leaves the device. Results render in
// a dropdown under the search box (#msg-results); a row jumps
// to the message in its thread. "Search earlier messages" walks incomplete
// threads' full history into the store (runBackfill), streaming new hits in,
// cancellable — the #228 time machine.
export const searchIdx = new SearchIndex(async (row, tid) => {
  try {
    const data = await decrypt(threadKeys[tid], row.blob);
    // Only plain chat prose is searchable — typed app events and reactions
    // have no text a member would hunt for.
    if (data.type || !data.text) return null;
    return { text: data.text, name: data.name || "", ts: data.ts || row.created_at * 1000 };
  } catch {
    return null;
  }
});

// The threads search covers: every chat-feed thread we hold a key for.
function searchableThreads() {
  return threads.filter((t) => chatAppFor(t.id) && threadKeys[t.id]);
}

let searchSeq = 0;
let searchTimer = null;
let searchBackfill = null; // { controller } while the deep walk runs

export function scheduleMessageSearch(query) {
  clearTimeout(searchTimer);
  const box = document.getElementById("msg-results");
  if (!box) return;
  if (!query || query.length < 2) {
    // Leaving search cancels any deep walk — its watermark persists, so a
    // later "Search earlier messages" resumes where it stopped.
    if (searchBackfill) searchBackfill.controller.abort();
    searchSeq++;
    box.classList.add("hidden");
    box.textContent = "";
    return;
  }
  searchTimer = setTimeout(() => runMessageSearch(query), 250);
}

// Ending the search goes through the real input path — value cleared plus an
// input event — so the name-filtered chat list resets in the same breath
// (shell.js owns that wiring) and scheduleMessageSearch hides the dropdown.
function clearSearch(refocus) {
  const filter = document.getElementById("chat-filter");
  if (!filter) return;
  filter.value = "";
  filter.dispatchEvent(new Event("input", { bubbles: true }));
  if (refocus) filter.focus();
}

// Scaffold rebuilds can remove the node holding focus; when that happens
// (focus fell to <body>) hand it back to the search box rather than stranding
// a keyboard user at the top of the document.
function rescueFocus() {
  if (document.activeElement !== document.body) return;
  const filter = document.getElementById("chat-filter");
  if (filter) filter.focus();
}

// The dropdown dismisses like the filter menu beside it: a click anywhere
// outside the search bar and the results ends the search. (A pick ends it
// too — the row's own onclick — before this listener sees the click.)
document.addEventListener("click", (e) => {
  const box = document.getElementById("msg-results");
  if (!box || box.classList.contains("hidden")) return;
  const bar = document.getElementById("chat-search");
  if (box.contains(e.target) || (bar && bar.contains(e.target))) return;
  clearSearch(false);
});

// Keyboard: ArrowDown from the search box walks into the results, Down/Up
// move through them (the footer affordance included), Up off the top returns
// to the box, and Escape ends the search from anywhere in it. Rows are real
// buttons, so Enter/Space and Tab already behave.
document.addEventListener("keydown", (e) => {
  const box = document.getElementById("msg-results");
  if (!box || box.classList.contains("hidden")) return;
  const filter = document.getElementById("chat-filter");
  const inBox = box.contains(e.target);
  if (e.key === "Escape" && (inBox || e.target === filter)) {
    e.preventDefault();
    clearSearch(true);
    return;
  }
  if (e.key !== "ArrowDown" && e.key !== "ArrowUp") return;
  const items = [...box.querySelectorAll("button")];
  if (e.target === filter) {
    if (e.key === "ArrowDown" && items.length) {
      e.preventDefault();
      items[0].focus();
    }
    return;
  }
  if (!inBox) return;
  const i = items.indexOf(e.target);
  if (i < 0) return;
  e.preventDefault();
  if (e.key === "ArrowUp") (i ? items[i - 1] : filter || items[0]).focus();
  else if (items[i + 1]) items[i + 1].focus();
});

async function runMessageSearch(query) {
  const mySeq = ++searchSeq;
  // Stream: render after each thread's ensure, so a big space's first search
  // shows hits as they decrypt instead of a long blank box.
  for (const t of searchableThreads()) {
    await searchIdx.ensureThread(t.id, await storeAllMessages(t.id));
    if (mySeq !== searchSeq) return; // superseded while decrypting
    renderSearchResults(query);
  }
}

// The results scaffold persists across renders: ONE aria-live status node
// whose text mutates (a recreated live region isn't reliably announced, and
// two would double-speak), a list rebuilt per render, and a single footer
// slot (the deeper-search affordance / the walk's Stop control — the latter
// outside the live region so it isn't re-announced).
function resultsScaffold() {
  const box = document.getElementById("msg-results");
  if (!box) return null;
  if (!box.firstChild) {
    const status = document.createElement("div");
    status.className = "msg-results-count";
    status.setAttribute("aria-live", "polite");
    const list = document.createElement("div");
    const footer = document.createElement("div");
    box.append(status, list, footer);
  }
  const [status, list, footer] = box.children;
  return { box, status, list, footer };
}

function renderSearchResults(query) {
  const s = resultsScaffold();
  if (!s) return;
  const hits = searchIdx.query(query);
  s.box.classList.remove("hidden");
  let statusText = hits.length
    ? `${hits.length}${hits.length === 50 ? "+" : ""} message${hits.length === 1 ? "" : "s"}`
    : "No messages found";
  // The deep walk's narration shares the single live region — one voice.
  if (searchBackfill) statusText += ` · ${searchBackfill.progress}`;
  if (s.status.textContent !== statusText) s.status.textContent = statusText;
  // Streaming renders rebuild the list; if focus is on a row, follow it to
  // the same hit in the new list so arrow-walking survives a repaint.
  const focused = document.activeElement;
  const focusKey = focused && focused.classList.contains("msg-result") ? focused.dataset.key : null;
  s.list.textContent = "";
  for (const h of hits) {
    const row = document.createElement("button");
    row.type = "button";
    row.className = "msg-result";
    const top = document.createElement("div");
    top.className = "msg-result-top";
    const who = document.createElement("span");
    who.className = "msg-result-who";
    who.textContent = h.name || "Someone";
    const where = document.createElement("span");
    where.className = "msg-result-where";
    where.textContent = `${threadName[h.tid] || "Chat"} · ${relTime(Math.floor(h.ts / 1000))}`;
    top.append(who, where);
    const snip = document.createElement("div");
    snip.className = "msg-result-snippet";
    snip.textContent = snippetFor(h.text, query);
    row.append(top, snip);
    row.dataset.key = `${h.tid}:${h.id}`; // focus-follow across streamed rebuilds
    row.onclick = () => {
      // A pick ends the search — dropdown closed, chat list unfiltered —
      // then lands on the message; scrollToMessage's flash marks the spot
      // (no sticky highlight to outlive a search that's already over).
      clearSearch(false);
      jumpToMessage(h.tid, h.id);
    };
    s.list.appendChild(row);
  }
  if (focusKey) {
    const again = [...s.list.children].find((r) => r.dataset.key === focusKey);
    if (again) again.focus();
  }
  renderSearchFooter(query);
}

// The footer slot: "Search earlier messages…" while any thread's history is
// partial, or the running walk's Stop control. Guarded by searchSeq so a slow
// mark read can't append a stale button over a newer render's footer.
async function renderSearchFooter(query) {
  const s = resultsScaffold();
  if (!s) return;
  if (searchBackfill) {
    s.footer.replaceChildren(searchBackfill.cancel);
    rescueFocus();
    return;
  }
  const mySeq = searchSeq;
  const incomplete = [];
  for (const t of searchableThreads()) {
    const mark = await storeBackfillMark(t.id);
    if (!mark || !mark.complete) incomplete.push(t.id);
  }
  if (mySeq !== searchSeq || searchBackfill) return; // superseded meanwhile
  const hadFocus = s.footer.contains(document.activeElement);
  s.footer.textContent = "";
  if (!incomplete.length) {
    rescueFocus();
    return;
  }
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "msg-result-deeper";
  btn.textContent = "Search earlier messages…";
  btn.onclick = () => startDeepSearch(query, incomplete);
  s.footer.replaceChildren(btn);
  if (hadFocus) btn.focus(); // the affordance keeps focus across its own rebuild
}

async function startDeepSearch(query, threadIds) {
  if (searchBackfill) return; // one walk at a time
  const controller = new AbortController();
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "msg-result-cancel";
  cancel.textContent = "Stop searching";
  cancel.onclick = () => controller.abort();
  searchBackfill = { controller, cancel, progress: "Searching…" };
  renderSearchResults(query); // swaps the footer button for Stop (sync up to the footer's first await)
  cancel.focus(); // the deeper-button press continues on the walk's one control
  try {
    for (const tid of threadIds) {
      if (controller.signal.aborted) break;
      await storeRunBackfill(tid, (before) => fetchMessagePage(tid, before), {
        signal: controller.signal,
        onPage: async ({ oldestAt, rows }) => {
          // Narrate how deep we've dug; index ONLY this page's rows (the
          // seen-set dedupes) — re-reading the whole thread per page would
          // make a long walk O(pages²).
          if (searchBackfill) {
            const d = oldestAt ? new Date(oldestAt * 1000) : null;
            searchBackfill.progress = d
              ? `Searching back to ${d.toLocaleDateString([], { month: "long", year: "numeric" })}…`
              : "Searching…";
          }
          await searchIdx.ensureThread(tid, rows || []);
          const q = (document.getElementById("chat-filter") || {}).value || "";
          if (q.trim().length >= 2) renderSearchResults(q.trim());
        },
      });
    }
  } finally {
    searchBackfill = null;
    const q = (document.getElementById("chat-filter") || {}).value || "";
    if (q.trim().length >= 2) renderSearchResults(q.trim());
  }
}

// One history page for the backfill walk (before=0 ⇒ the most recent page).
async function fetchMessagePage(threadId, before) {
  const q = before ? `&before=${before}&limit=200` : "&limit=200";
  const r = await (
    await fetch(`/api/messages?token=${encodeURIComponent(session.token)}&thread=${encodeURIComponent(threadId)}${q}`)
  ).json();
  return r.messages || [];
}

// Open the hit's thread and land on the message: page history back (bounded,
// DOM-guided — the oldest rendered bubble's data-id is the cursor) until the
// sid is in the feed, then reuse the reply-jump's scroll + flash.
async function jumpToMessage(tid, sid) {
  await openThreadFn(tid);
  const pane = document.getElementById("app-pane");
  const feed = pane && pane.querySelector(".chatapp-feed");
  if (!feed) return;
  for (let i = 0; i < 12 && !feed.querySelector(`.msg[data-id="${sid}"]`); i++) {
    const first = feed.querySelector(".msg[data-id]");
    const oldest = first ? +first.dataset.id : 0;
    if (!oldest || oldest <= sid) break;
    if (!(await chatAppLoadOlder(tid, oldest))) break;
  }
  scrollToMessage(feed, sid);
  // Move focus with the navigation (the result button may now be hidden —
  // mobile swaps the sidebar for the thread — and focus must never strand on
  // an offscreen control). The bubble itself takes it; a deleted/never-found
  // target falls back to the composer.
  const target = feed.querySelector(`.msg[data-id="${sid}"]`);
  const focusEl = target || document.querySelector(".chatapp-root .composer .composer-input");
  if (focusEl) {
    if (target) target.tabIndex = -1;
    focusEl.focus({ preventScroll: true });
  }
}
