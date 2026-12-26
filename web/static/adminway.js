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
import { notesInChat } from "/static/adminchat.js";
import { fetchFiles } from "/static/lazyparts.js";
import { adminAuth } from "/static/peoplebridge.js";
import { session, roster, myUserId, threadApp, threadKeys, activeId, unread, ws } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";
import { GONE, LOAD, placeIn } from "/static/admintopics.js";

const CHATS = "Back to chats";
const SETTINGS = "Settings";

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
  // What's new is in Admin's chat before anyone looks, once there's nothing
  // better to do.
  (window.requestIdleCallback || setTimeout)(() => adminChatOpened(adminThread()));
  return follow();
}

// adminChatOpened: Admin's own chat. On the web it's what's new, and a line for
// each report and request to join; the settings are on the page, a button away.
export function adminChatOpened(id) {
  if (window.__lchatEmbed || !id || id !== adminThread() || !verbs.isAdmin()) return;
  notesInChat(id).catch(() => {}); // the next time it's opened
}

export function paintSettingsButton(id) {
  const want = !window.__lchatEmbed && !!id && id === adminThread() && verbs.isAdmin();
  const button = document.getElementById("admin-settings");
  if (!want || button) return want || !button ? undefined : button.remove();
  injectStyles("adminsettings", ".admin-settings { flex: none; min-height: 34px; padding: 6px 14px; font-size: 14px; background: var(--bubble-them); color: var(--ink); } .admin-settings:focus-visible { outline: 2px solid var(--ink); outline-offset: 2px; }");
  const menu = document.getElementById("thread-menu-wrap");
  menu.before(h("button", { type: "button", id: "admin-settings", class: "admin-settings", onclick: () => openAdmin() }, SETTINGS));
}

// openFromLine: the button on one of that chat's lines. What it hands back is
// said under the line.
export function openFromLine(topic) {
  if (!verbs.isAdmin()) return GONE;
  openAdmin(topic);
  return null;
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
const GATHER = 3000;
const QUIET = 20_000; // how long to go without hearing anything before saying so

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
      await fetchFiles(PARTS.map((name) => name + ".js"), QUIET);
      const m = await import("/static/adminpage.js");
      if (page !== mine || !verbs.isAdmin()) return; // closed, or no longer an admin
      if (shown) return shown.show(placeIn(location.hash) || { topic: "", id: "" });
      page.replaceChildren();
      made = m.mount(page);
    } catch (e) {
      console.error("admin page:", e);
      if (page === mine && !shown) say(LOAD, h("button", { type: "button", onclick: follow }, "Try again"));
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
  Promise.resolve(verbs.resolveAppThread("admin")).then(adminChatOpened).catch(() => {});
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
// had opened, and Admin's own chat its button, or the panel in the apps.
export function adminRoleChecked() {
  const me = roster.find((e) => e.user_id === myUserId);
  if (!me) return; // not read yet, or not this person's list
  const admin = me.role === "admin";
  if (page && admin === (told === GONE)) admin ? follow() : say(GONE);
  if (shown) shown.people(); // someone may have joined, left, or become an admin
  paintSettingsButton(activeId);
  const panel = document.querySelector("#thread-view .admin-root"); // only in the apps
  if (panel && !!panel.querySelector(".admin-gone") === admin) verbs.renderActiveSurfaces();
}

// The dot on Admin's chat, for what an admin hasn't looked at. waiting is what
// lit it; a dot from before this page was loaded is for what the last line there
// is about.
const waiting = new Set();
const LINES = { "admin.report": "reports", "admin.ask": "invites" }; // apps/admin.js
let lastLine = "reports";
// stillWaiting: the list of chats has been read again, and type is the last
// thing in this one. A line is written a little after its dot is lit, and only
// by a window someone can see, so that mustn't put the dot out.
export function stillWaiting(id, type) {
  if (id !== adminThread()) return false;
  lastLine = LINES[type] || lastLine;
  return waiting.size > 0 && !!unread[id];
}
function light(topic) {
  const id = adminThread();
  if (!id || id === activeId || looking(topic)) return;
  if (!unread[id]) waiting.clear(); // read since, here or on another device
  else if (!waiting.size) waiting.add(lastLine);
  waiting.add(topic);
  unread[id] = true;
  verbs.renderThreadList();
}

// looking: this topic is on screen, in a window someone can see.
const looking = (topic) => !!shown && shown.topic() === topic && document.visibilityState === "visible";
// lineRead: a line in Admin's chat is read already when what it's about is on
// screen, unless something else there is still to be seen.
export function lineRead(id, type) {
  const topic = LINES[type];
  return !!topic && id === adminThread() && looking(topic) && ![...waiting].some((t) => t !== topic);
}

// topicRead: adminpage.js has drawn this topic, so what's in it has been seen.
export function topicRead(topic) {
  const id = adminThread();
  if (!looking(topic) || !id || !unread[id]) return;
  if (!waiting.size) waiting.add(lastLine);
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
      askLine();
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
  light("reports");
  const n = Number(msg.n) || 1;
  banner("New report", n > 1 ? `${n} reports are waiting for review.` : "A report is waiting for review.", "reports");
  writeLine("admin.report", n).catch(() => {});
  return true;
}

// writeLine: two visible devices of the same admin could both write it — a rare,
// benign duplicate in a personal stream; the dot is per-device and immune.
async function writeLine(type, n) {
  const id = adminThread();
  if (!id || document.visibilityState !== "visible" || !threadKeys[id]) return false;
  const blob = await encrypt(threadKeys[id], { type, n, name: session.name || "", uid: myUserId, ts: Date.now() });
  if (!ws || ws.readyState !== WebSocket.OPEN) return false;
  ws.send(JSON.stringify({ type: "msg", thread_id: id, blob }));
  return true;
}

// askLine: someone has asked to join. Each request is a frame of its own, so it
// waits a moment and writes one line for however many are waiting by then. None
// while the last one is still unread: that already says so.
let asking = 0;
let asked = false;
function askLine() {
  if (asking || (asked && unread[adminThread()])) return;
  asking = setTimeout(async () => {
    asking = 0;
    const r = await fetch("/api/admin/join-requests", { headers: adminAuth() }).catch(() => null);
    const n = r && r.ok ? ((await r.json().catch(() => ({}))).requests || []).length : 0;
    asked = n > 0 && (await writeLine("admin.ask", n).catch(() => false));
  }, GATHER);
}
