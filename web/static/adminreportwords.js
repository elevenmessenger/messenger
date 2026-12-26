// 🤖 adminreportwords.js: the words on Admin's Reports pages, kept free of the
// DOM so they can be tested (test/adminreportwords.test.mjs). Paul approved
// them on 25 December 2026; a change goes back through copy review.
import { dayOf, reportCount } from "./adminwords.js";

export const INTRO = "A report is one side of the story. You see only what was sent with it.";
export const openTab = (n) => (n ? "Open, " + n.toLocaleString() : "Open");
export const CLOSED = "Closed";
export const NONE = "No open reports. Quiet is good.";
export const NONE_CLOSED = "No closed reports yet.";
export const LOCKED = "You can’t read this one. It was locked for the people who were admins when it was sent.";
export const DO = "What to do";
export const CLOSE = "Close, nothing needed";
export const FAIL = "That couldn’t be done. Try again.";
export const LOG = "What admins have done";
export const LOG_NONE = "Nothing yet. What admins do about people and links will be listed here.";
export const WARNING = "Someone reported how you’ve behaved here. Please keep this space welcoming. If it carries on, you may be removed.";
export const WARN_SEND = "Send the warning";
export const LEVEL = "Remove an access level…";

export const said = (who) => "What " + within(who) + " said";
export const messages = (n) => (n === 1 ? "The message" : "The messages");
export const often = (who, n) => `${who} has sent ${reportCount(n)}`;
export const warn = (who) => `Send ${who} a warning…`;
export const fromGroup = (group) => "Remove from " + group;

// within: "A former member" (peoplebridge.js) when it isn't the first word.
const within = (who) => (who === "A former member" ? "a former member" : who);

// The reasons someone picks from when they send a report (moderation.js). No
// reason when it can't be read.
const REASONS = { spam: "spam", harassment: "harassment", other: "something else" };
export function titleOf(rep) {
  const given = rep.content && rep.content.category, why = Object.hasOwn(REASONS, given) && REASONS[given];
  return rep.reported_name + (why ? ": " + why : "");
}

// timeOf: "Today, 14:10". Seconds in.
export function timeOf(ts, now = Date.now()) {
  const day = dayOf(ts, now);
  return day[0].toUpperCase() + day.slice(1) + ", " + new Date(ts * 1000).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}
export const fromLine = (rep, now) => `From ${within(rep.reporter_name)}${rep.group_name ? ", in " + rep.group_name : ""}. ${timeOf(rep.created_at, now)}`;

// What was done about it, by the names the server has for each.
const OUTCOMES = {
  dismissed: "Nothing was needed.",
  warned: "A warning was sent.",
  removed_thread: "They were removed from the chat.",
  demoted: "An access level was removed.",
  removed_space: "They were removed from the space.",
  banned: "They were banned.",
};
export const closedLine = (rep) => [`Closed by ${rep.resolved_name || "an admin"}.`, OUTCOMES[rep.action]].filter(Boolean).join(" ");

// What an admin did, in the list of everything admins have done.
// __S__ is who they did it to.
export const DEEDS = {
  "member.removed": "removed __S__ from the space",
  "member.warned": "warned __S__",
  "thread.removed": "removed __S__ from a group",
  "level.removed": "removed an access level from __S__",
  "report.resolved": "closed a report",
  "member.banned": "banned __S__",
  "invites.paused": "paused member invites",
  "invites.resumed": "resumed member invites",
  "joinlink.created": "created a join link",
  "joinlink.paused": "paused a join link",
  "joinlink.resumed": "resumed a join link",
  "joinlink.revoked": "deleted a join link",
  "joinlink.rotated": "gave a join link a new address",
  "joinlink.approval.auto": "set a join link to let anyone in",
  "joinlink.approval.manual": "set a join link so an admin lets each person in",
  "join.approved": "let __S__ in from a join link",
  "join.declined": "declined a request to join",
  "join.auto": "came in from a join link", // no admin did it, so it's said of who came in
  "admin.added": "made __S__ an admin",
  "admin.removed": "removed __S__ as an admin",
};
export function deedLine(e) {
  const self = e.action === "admin.removed" && e.actor_id === e.subject_id;
  // A function, so a name with "$&" in it stays as it is.
  const did = (self ? "stopped being an admin" : DEEDS[e.action] || e.action).replace("__S__", () => e.subject_name || "a member");
  const who = e.action === "join.auto" ? e.subject_name || "A member" : e.actor_name;
  return `${who} ${did}` + (e.action === "report.resolved" && OUTCOMES[e.detail] ? ". " + OUTCOMES[e.detail] : "");
}
