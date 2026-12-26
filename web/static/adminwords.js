// 🤖 adminwords.js: the words on Admin's Overview and People pages, kept free of
// the DOM so they can be tested (test/adminwords.test.mjs). Paul approved them
// on 25 December 2026; a change goes back through copy review.
import { nameList } from "./format.js";

const many = (n, one, more) => (n === 1 ? one : `${n.toLocaleString()} ${more}`);

export const NEEDS = "Needs you";
export const CLEAR = "Nothing’s waiting for you.";
export const LATELY = "Joined lately";
export const SEARCH = "Search people";
export const NOMATCH = "No one here has that name.";
export const WAITING = "Invited, not here yet";

export const reportCount = (n) => many(n, "1 report", "reports");
export const askingCount = (n) => many(n, "1 person asking to join", "people asking to join");
export const namedIn = (n) => "Named in " + reportCount(n);

// aboutWho: who the open reports name, the latest first. people is an id and a
// name for each report, so two people with one name still count as two.
export function aboutWho(people) {
  const names = [...new Map(people.map((p) => [p.id, p.name])).values()];
  if (names.length < 3) return names.length ? "About " + nameList(names) : "";
  return `About ${names[0]} and ${(names.length - 1).toLocaleString()} others`;
}

// daysAgo counts by the calendar, so late last night is yesterday. Seconds in.
function daysAgo(ts, now) {
  const day = (ms) => { const d = new Date(ms); return Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()) / 86400000; };
  return Math.max(0, day(now) - day(ts * 1000));
}

// dayOf: "today", "yesterday", "Tuesday", then the date.
export function dayOf(ts, now) {
  const n = daysAgo(ts, now), d = new Date(ts * 1000);
  return n === 0 ? "today" : n === 1 ? "yesterday" : n < 7 ? d.toLocaleDateString([], { weekday: "long" }) : dateOf(ts, now);
}
// dateOf has the year only when it isn't this one.
export function dateOf(ts, now) {
  const d = new Date(ts * 1000);
  return d.toLocaleDateString([], { day: "numeric", month: "long", ...(d.getFullYear() !== new Date(now).getFullYear() && { year: "numeric" }) });
}

export function invitedAgo(ts, now = Date.now()) {
  const n = daysAgo(ts, now);
  return n === 0 ? "Invited today" : n === 1 ? "Invited yesterday" : `Invited ${n.toLocaleString()} days ago`;
}
export const notJoined = (ts, now) => invitedAgo(ts, now) + ". Hasn’t joined yet.";
// waitingLine is what a person's page says about an invite nobody has used.
export const waitingLine = (p, now) => notJoined(p.created_at, now) + (p.joins_as_admin ? " They’ll be an admin when they join." : "");

// how someone got in: the link's own name, or who invited them. Empty when
// the space doesn't know.
export function cameBy(p) {
  if (p.joined_via) return /\blink$/i.test(p.joined_via) ? p.joined_via : p.joined_via + " link";
  return p.invitedByName ? "Invited by " + p.invitedByName : "";
}
export function joinedLine(p, now = Date.now()) {
  const how = cameBy(p), when = dayOf(p.joined_at, now);
  return how ? `${how}, ${when}` : when[0].toUpperCase() + when.slice(1);
}

// paying: whether someone has a payment coming up for any of these levels. Only
// an admin is told, and taking them out of the space ends it (endsubs.go).
export const paying = (levels, id) => (levels || []).some((l) => (l.paying || []).includes(id));
const PAYMENTS = " Their payments for access levels stop straight away. Nothing is refunded automatically.";

// What a button on someone's page asks first: the question, what it means, and
// the button that does it.
export const ASK = {
  make: (who) => ({ title: `Make ${who} an admin?`, body: "They’ll be able to change everything here, remove people, and read new reports. They won’t be able to read earlier ones.", yes: MAKE }),
  undo: (who) => ({ title: `Remove ${who} as an admin?`, body: "They’ll stay in the space, but won’t be able to open Admin or read new reports.", yes: UNDO }),
  self: () => ({ title: "Stop being an admin?", body: "You’ll stay in the space. To be an admin again, you’d need another admin to make you one.", yes: SELF }),
  remove: (who, pays) => ({ body: `Remove ${who} from this space? Their messages will be deleted too.${pays ? PAYMENTS : ""} This can’t be undone.`, yes: REMOVE, danger: true }),
  ban: (who, pays) => ({ body: `Remove and ban ${who}? Their messages will be deleted too, and the key they use now won’t work on any invite. They could still come back as a new person, if someone invites them.${pays ? PAYMENTS : ""} This can’t be undone.`, yes: BAN, danger: true }),
  cancel: () => ({ body: "Cancel this invite? The link will stop working.", yes: CANCEL, no: "Keep it", danger: true }),
};

export const MAKE = "Make an admin";
export const MAKE_SUB = "They could change everything here, and remove people.";
export const UNDO = "Remove as an admin";
export const SELF = "Stop being an admin";
export const REMOVE = "Remove from the space";
export const REMOVE_SUB = "They can come back with a new invite.";
export const BAN = "Remove and ban";
export const BAN_SUB = "The key they use now won’t work on any invite.";
export const CANCEL = "Cancel this invite";
export const REMOVE_FAILED = "They couldn’t be removed. Try again.";
export const BAN_FAILED = "They couldn’t be banned. Try again.";
export const CANCEL_FAILED = "The invite couldn’t be cancelled. Try again.";
export const LAST = "A space needs at least one admin. Make someone else an admin first.";
export const NOT_JOINED = "They can be made an admin once they’ve joined.";
export const FAILED = "That couldn’t be changed. Try again.";
export const made = (who) => `${who} is an admin now.`;
export const undone = (who) => `${who} isn’t an admin any more.`;
