// 🤖 adminlinkwords.js: the words on Admin's Invites and links pages, kept free
// of the DOM so they can be tested (test/adminlinkwords.test.mjs). Paul approved
// them on 25 December 2026, or they were in Eleven already; a change goes back
// through copy review.
import { cameBy, dateOf, dayOf } from "./adminwords.js";
import { joinsLabel } from "./knock.js";

export const ASKING = "Asking to join";
export const NO_ONE = "No one’s waiting.";
export const LOCKED = "You can’t read their name or note. They were locked for the people who were admins at the time.";
export const LINKS = "Join links";
export const LINKS_FOOT = "One link for everyone, for a newsletter or a poster.";
export const NEW = "New join link…";
export const NEW_TITLE = "New join link";
export const MEMBERS = "Members can invite people";
export const ADMIN = "Invite an admin…";
export const ADMIN_SUB = "Whoever uses the link can change everything here.";
export const SHARE = "Share…";
export const WHO = "Who gets in";
export const ASK_FIRST = "You let each person in";
export const ANYONE = "Anyone with the link";
export const MANY = "How many people";
export const STOPS = "Stops working";
export const PAUSE = "Pause this link";
export const RESUME = "Turn this link back on";
export const ADDRESS = "Give it a new address";
export const ADDRESS_SUB = "The old one stops working.";
export const DELETE = "Delete this link";
// Why "Anyone with the link" can't be chosen: under it on a new link, and under
// the list it's in on a link's own page.
export const NO_BOT_NEW = "Needs Eleven in this space, to hand new people the key when no admin is around. Turn Eleven on in Apps and bots.";
export const NO_BOT = "“Anyone with the link” needs Eleven in this space, to hand new people the key when no admin is around. Turn Eleven on in Apps and bots.";

// stateOf: why a link isn't letting anyone in, or nothing.
export function stateOf(l, now = Date.now()) {
  if (l.paused) return "Paused";
  if (l.expires_at && now / 1000 >= l.expires_at) return "Expired";
  return l.max_joins && l.joins >= l.max_joins ? "Full" : "";
}
export const linkLine = (l) => `${l.approval === "auto" ? ANYONE : ASK_FIRST}. ${joinsLabel(l.joins, l.max_joins)}`;
export const askedLine = (q, now = Date.now()) => `${q.link_label ? cameBy({ joined_via: q.link_label }) : "Via a join link"}, ${dayOf(q.created_at, now)}`;

// What the two lists on a link's page offer: a value and its words. What the
// link has now is always one of them, whatever it was made with.
const withNow = (choices, now, words) => (choices.some(([v]) => v === now) ? choices : [...choices, [now, words(now)]]).sort(([a], [b]) => (a || Infinity) - (b || Infinity));
const upTo = (n) => (n ? "Up to " + n.toLocaleString() : "No limit");
export const manyChoices = (now = 0) => withNow([0, 10, 50, 100].map((n) => [n, upTo(n)]), now, upTo);
// A link stops at the end of the day it says, by this admin's clock.
export function stopsChoices(now = 0, today = Date.now()) {
  const until = (ts) => (ts ? dateOf(ts, today) : "Never");
  const after = (days) => { const d = new Date(today); d.setDate(d.getDate() + days); return Math.floor(d.setHours(23, 59, 59, 0) / 1000); };
  return withNow([0, after(1), after(7), after(30)].map((ts) => [ts, until(ts)]), now, until);
}
