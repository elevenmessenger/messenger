// 🤖 adminway.js: the way into Admin on the web, and out of it again.
//
// Admin is a page of its own over the chats, at #admin or #admin/<topic>, so
// the browser's Back, a reload and a tapped notification all land where they
// should. What's in the page is adminpage.js, fetched the first time it opens.
// This half is small and loaded with the chats: opening and closing, what
// happens when someone stops being an admin, and the live frames only admins
// get.
//
// Inside the iPhone and Mac apps (window.__lchatEmbed) there is no page: their
// Admin is still the thread's panel, in a window of its own.
import { encrypt } from "/static/crypto.js";
import { openAppThread } from "/static/apps.js";
import { injectStyles } from "/static/appmount.js";
import { h } from "/static/dom.js";
import { ICON_CHEVRON_LEFT } from "/static/icons.js";
import { session, roster, myUserId, threadApp, threadKeys, activeId, unread, ws } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";
import { GONE, LOAD, placeIn } from "/static/admintopics.js";

const CHATS = "Back to chats";

// A trip to Stripe leaves the page, and comes back to the chats (shell.js's
// completeOAuthReturn). stripe is how it ended, until Access levels has said so.
let stripe = null;
export function takeStripe() {
  const was = stripe;
  stripe = null;
  return was;
}
if (!window.__lchatEmbed) window.addEventListener("lchat:billing-changed", (e) => {
  stripe = !!e.detail.ok;
  if (verbs.isAdmin()) openAdmin("levels");
});

let page = null; // the page, while it's open
let shown = null; // what adminpage.js drew in it: { show(place), topic(), refresh(), people(), seen() }
let told = ""; // the one line it shows instead: GONE or LOAD
let behind = []; // what it covers, out of reach of the keyboard and screen readers
let before = null; // what had the focus

const styles = `
/* isolation: the page covers the chats, never a sheet or a dialog. */
.tt-body:has(> .adminpage) { position: relative; isolation: isolate; }
.adminpage { position: absolute; inset: 0; z-index: 85; display: flex; background: var(--bg); color: var(--ink); text-align: left; }
.adminpage [hidden] { display: none !important; }
.adminpage-chats { display: inline-flex; align-items: center; gap: 4px; min-height: 40px; padding: 6px 12px 6px 6px; background: none; color: var(--ink); }
.adminpage-chats svg { width: 20px; height: 20px; }
.adminpage-chats:hover { background: color-mix(in srgb, var(--ink) 6%, transparent); }
.adminpage :is(button, a, summary, select):focus-visible { outline: 2px solid var(--ink); outline-offset: 2px; }
.adminpage-says { margin: auto; padding: 24px; max-width: 420px; text-align: center; }
.adminpage-says p { margin: 0 0 18px; font-size: 16px; line-height: 1.45; text-wrap: pretty; }
/* These take the focus so a screen reader starts there; nothing to press. */
.adminpage :is(h1, p):focus { outline: none; }
.adminpage-says div { display: flex; gap: 10px; justify-content: center; flex-wrap: wrap; }
`;

export function backToChats() {
  const arrow = h("span", { "aria-hidden": "true", style: "display:contents" });
  arrow.innerHTML = ICON_CHEVRON_LEFT; // static, in-code
  return h("button", { type: "button", class: "adminpage-chats", onclick: closeAdmin }, arrow, CHATS);
}

// openAdmin: every way in goes through here.
// instead: in place of the address it's leaving, when there's nothing to go
// back to (someone who has just been removed).
export async function openAdmin(topic = "", instead) {
  if (window.__lchatEmbed) return openAppThread("admin");
  const to = "#admin" + (topic ? "/" + topic : "");
  if (location.hash !== to) history[instead ? "replaceState" : "pushState"](null, "", to);
  await follow();
}

export function closeAdmin() {
  if (!page) return;
  if (placeIn(location.hash)) history.pushState(null, "", location.pathname + location.search);
  takeDown();
}

// startAdmin, once the chats are up: the address may already ask for Admin,
// and from here on the page follows it.
export function startAdmin() {
  if (window.__lchatEmbed) return;
  window.addEventListener("popstate", follow);
  document.addEventListener("visibilitychange", () => shown && shown.seen());
  return follow();
}

// PARTS is everything the page is made of that the chats haven't loaded
// already; test/admintopics.test.mjs works the list out again and compares.
//
// They're all fetched before the page is imported, because some browsers
// (Chrome 151) remember an import that failed: "Try again" would fail without
// asking the server until the whole page was reloaded, and a reload loses a
// message that's being edited. A fetch that failed can be made again, and the
// import then finds the files in the browser's cache.
export const PARTS = ["adminappsbridge", "adminappspage", "adminappswords", "adminask", "adminbotspage", "adminlevelsbridge", "adminlevelspage", "adminlevelwords", "adminlinkspage", "adminlinkwords", "adminoverview", "adminpage", "adminpanel", "adminpanel-joinlinks", "adminpanel-levels", "adminpanel-reports", "adminpeoplepage", "adminprofilepage", "adminreportspage", "adminreportwords", "adminrows", "adminserverpage", "adminspacewords", "adminwords", "aimodels", "contribute-ui", "invitelink"];
const fetchParts = () => Promise.all(PARTS.map(async (name) => {
  const path = `/static/${name}.js`;
  const r = await fetch(import.meta.resolve ? import.meta.resolve(path) : path);
  if (!r.ok) throw new Error(path + ": " + r.status);
  await r.arrayBuffer(); // all of it, or it isn't kept
}));

// follow makes the page match the address.
async function follow() {
  if (!placeIn(location.hash)) return takeDown();
  if (!verbs.isAdmin()) {
    if (page) return say(GONE);
    // Someone who isn't an admin here has nothing to open.
    return history.replaceState(null, "", location.pathname + location.search);
  }
  if (!page) putUp();
  if (!shown) {
    const mine = page;
    let made;
    try {
      await fetchParts();
      const m = await import("/static/adminpage.js");
      if (page !== mine || !verbs.isAdmin()) return; // closed, or no longer an admin
      if (shown) return shown.show(placeIn(location.hash) || { topic: "", id: "" });
      page.replaceChildren();
      made = m.mount(page);
    } catch (e) {
      console.error("admin page:", e);
      if (page === mine) say(LOAD, h("button", { type: "button", onclick: follow }, "Try again"));
      return;
    }
    shown = made;
    told = "";
  }
  shown.show(placeIn(location.hash) || { topic: "", id: "" });
}

function putUp() {
  const body = document.querySelector(".tt-body");
  injectStyles("adminway", styles);
  before = document.activeElement;
  behind = [...body.children].filter((el) => !el.inert);
  for (const el of behind) el.inert = true;
  page = h("div", { class: "adminpage" });
  body.append(page);
  // Admin's own chat is where the release notes and the dot for a new report
  // go, so it has to be there even for an admin who only ever uses this page.
  Promise.resolve(verbs.resolveAppThread("admin")).catch(() => {});
}

function takeDown() {
  if (!page) return;
  page.remove();
  page = shown = null;
  told = "";
  for (const el of behind) el.inert = false;
  behind = [];
  if (before && before.isConnected) before.focus();
  before = null;
}

// say puts one line where the page was. Everything the page had opened goes.
function say(text, again) {
  shown = null;
  told = text;
  const line = h("p", { tabindex: "-1", role: "status" }, text);
  page.replaceChildren(h("div", { class: "adminpage-says" }, line, h("div", null, again, h("button", { type: "button", class: again ? "secondary" : null, onclick: closeAdmin }, CHATS))));
  line.focus();
}

// adminRoleChecked: the list of people has just been read again, and it says
// who is an admin. Someone who no longer is loses the page and the reports it
// had opened, and so does Admin's own chat if that's the one on screen.
export function adminRoleChecked() {
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me) return; // not read yet, or not this person's list
  const admin = me.role === "admin";
  if (page && admin === (told === GONE)) admin ? follow() : say(GONE);
  const panel = document.querySelector("#thread-view .admin-root");
  if (shown) shown.people(); // someone may have joined, left, or become an admin
  if (panel && threadApp[activeId] === "admin" && !!panel.querySelector(".admin-gone") === admin) verbs.renderActiveSurfaces();
}

// The dot on Admin's chat, for what an admin hasn't looked at. waiting is what
// lit it; a dot from before this page was loaded is for a report, the only one
// that leaves a line there (apps/admin.js).
const waiting = new Set();
// stillWaiting: a request to join leaves no line, so reading the list of chats
// again mustn't put its dot out.
export const stillWaiting = (id) => waiting.size > 0 && !!unread[id] && id === adminThread();
function light(topic) {
  const id = adminThread();
  if (!id || id === activeId || looking(topic)) return;
  if (!unread[id]) waiting.clear(); // read since, here or on another device
  else if (!waiting.size) waiting.add("reports");
  waiting.add(topic);
  unread[id] = true;
  verbs.renderThreadList();
}

// looking: this topic is on screen, in a window someone can see.
const looking = (topic) => !!shown && shown.topic() === topic && document.visibilityState === "visible";
// readingReports: a line in Admin's chat about a report is read already when
// Reports is on screen, unless someone asking to join is still to be seen.
export const readingReports = (id) => id === adminThread() && looking("reports") && !waiting.has("invites");

// topicRead: adminpage.js has drawn this topic, so what's in it has been seen.
export function topicRead(topic) {
  const id = adminThread();
  if (!looking(topic) || !id || !unread[id]) return;
  if (!waiting.size) waiting.add("reports");
  if (!waiting.delete(topic) || waiting.size) return;
  unread[id] = false;
  verbs.markThreadRead(id); // and on their other devices
  verbs.renderThreadList();
}

function adminThread() {
  return Object.keys(threadApp).find((id) => threadApp[id] === "admin");
}

// A banner while the tab is out of sight. Tapping it opens what it's about.
function banner(title, body, topic) {
  if (typeof Notification === "undefined" || Notification.permission !== "granted" || document.visibilityState === "visible") return;
  try {
    const n = new Notification(title, { body, tag: "lchat-app-admin" });
    n.onclick = () => { window.focus(); n.close(); openAdmin(topic); };
  } catch {}
}

function repaint() {
  verbs.renderActiveSurfaces();
  if (shown) shown.refresh();
}

// adminFrame handles the frames only admins' connections get. False for any
// other frame.
export function adminFrame(msg) {
  if (msg.type === "join_requested" || msg.type === "join_request_decided") {
    // A new request lights the Admin thread's dot (and a hidden tab's banner);
    // either frame repaints an open queue.
    if (!verbs.isAdmin()) return true;
    if (msg.type === "join_requested") {
      light("invites");
      banner("Someone asked to join", "Their request is waiting in the Admin app.", "invites");
    }
    repaint();
    return true;
  }
  if (msg.type === "report_filed") {
    // A report just landed. If its queue is on screen it repaints; push covers
    // the rest.
    if (verbs.isAdmin()) repaint();
    return true;
  }
  if (msg.type !== "report_notice") return false;
  // The server's once-per-burst report signal (throttled server-side). The
  // FRAME drives the dot and the hidden-tab banner — a self-posted bubble can't
  // light your own dot — and one visible session writes the durable line into
  // the Admin stream. Fully closed apps are covered by the plaintext push.
  const id = adminThread();
  light("reports");
  const n = Number(msg.n) || 1;
  banner("New report", n > 1 ? `${n} reports are waiting for review.` : "A report is waiting for review.", "reports");
  // Two visible devices of the same admin could both write the line — a rare,
  // benign duplicate in a personal stream; the dot logic above is per-device
  // and immune.
  if (id && document.visibilityState === "visible" && threadKeys[id] && ws && ws.readyState === WebSocket.OPEN) {
    const payload = { type: "admin.report", n, name: session.name || "", uid: myUserId, ts: Date.now() };
    encrypt(threadKeys[id], payload)
      .then((blob) => ws.send(JSON.stringify({ type: "msg", thread_id: id, blob })))
      .catch(() => {});
  }
  return true;
}
