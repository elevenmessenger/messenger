// 🤖 adminlevelwords.js: the words on Admin's Access levels pages, and what
// decides between them, kept free of the DOM so they can be tested
// (test/adminlevelwords.test.mjs). A change goes through copy review.

const several = (n, one, more) => (n === 1 ? one : more(n.toLocaleString()));

export const INTRO = "A level is a set of people. Groups can be kept to one level.";
export const NEW = "New level…";
export const NONE = "No levels yet.";

// ---- a new one ----
export const NEW_TITLE = "New level";
export const NEW_YES = "Make this level";
export const NAME = "Name";
export const NAME_HINT = "Such as Coaches, Family or Founders.";
export const NEED_NAME = "Give the level a name first.";
export const NEW_FAILED = "The level couldn’t be made. Try again.";

// ---- one level ----
export const MEMBERS = "Members";
export const SEE = "Who can see who’s in it";
export const SEEN_BY = [["shown", "Everyone"], ["hidden", "Only its members"], ["user", "Members choose"]];
export const NOT_IN = "To keep a group to this level, you need to be in it yourself.";
export const LOST = "This level can’t be used any more, because the last person in it has left. Delete it and make a new one.";
export const DELETE = "Delete this level";
export const DELETE_NO = "A group is still kept to this level. Change the group first.";
export const waiting = (n) => several(n, "1 person is waiting for their key to this level. They’ll get it when someone who has it opens Eleven on the web.",
  (many) => `${many} people are waiting for their keys to this level. They’ll get them when someone who has one opens Eleven on the web.`);
// What people pay for a level ends when an admin takes them out of it or deletes
// it (internal/messenger/endsubs.go). Something bought once has nothing to end.
// Somebody can be paying for one that's no longer for sale: the server tells an
// admin who (internal/messenger/levelpeople.go).
export const paidFor = (level) => level.price_cents > 0 || (level.paying || []).length > 0;
export const deleteLevel = (name, paid) => `Delete “${name}”? The people in it stay in the space.` + (paid ? " Any monthly or yearly payments for it stop straight away. Nothing is refunded automatically." : "");

// ---- who's in it ----
export const FIND = "Search people";
export const NO_KEY = "Waiting for their key";
export const TAKE_OUT = "Remove from this level";
export const STOPS = "Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically.";
// takeOut: what to ask first, or "" when there's nothing to ask. only: nobody
// else has the key, and a level is never given a second one.
export function takeOut(name, { only, paid }) {
  const why = [only && "Nobody else has the key to it yet, so it could never be used again.",
    paid && STOPS].filter(Boolean);
  return why.length ? [`Remove ${name} from this level?`, ...why].join(" ") : "";
}

// ---- its price ----
export const PRICE = "Price";
export const NOT_FOR_SALE = "Not for sale";
export const AMOUNT = "Amount";
export const CURRENCY = "Currency";
export const CURRENCIES = [["eur", "EUR (€)"], ["usd", "USD ($)"], ["gbp", "GBP (£)"]];
export const BILLED = "Billed";
export const PRICE_NOTE = "Anyone paying now keeps the price they started with.";
export const BAD_AMOUNT = "Enter an amount, such as 5 or 7.50.";
export const PRICE_FAILED = "The price couldn’t be saved. Try again.";
export const STOP = "Stop selling it";
export const STOP_SUB = "Anyone paying now carries on.";
// Paying once isn't offered here, but a level may already be sold that way.
export const billed = (now) => [["month", "Monthly"], ["year", "Yearly"], ...(now === "once" ? [["once", "Once"]] : [])];

const EACH = { month: " a month", year: " a year", once: " once" };
export function priceLine({ price_cents: cents, currency, interval }) {
  if (!cents) return NOT_FOR_SALE;
  const digits = cents % 100 ? 2 : 0;
  return new Intl.NumberFormat(undefined, { style: "currency", currency: currency || "eur", minimumFractionDigits: digits, maximumFractionDigits: digits }).format(cents / 100) + (EACH[interval] || EACH.month);
}
// centsIn reads what was typed, or gives back 0. The most is what the server takes.
export function centsIn(typed) {
  const m = /^(\d{1,6})(?:[.,](\d{1,2}))?$/.exec(typed.trim());
  const cents = m ? Number(m[1]) * 100 + Number((m[2] || "").padEnd(2, "0")) : 0;
  return cents <= 100_000_00 ? cents : 0;
}
export const amountOf = (cents) => (cents ? (cents / 100).toFixed(cents % 100 ? 2 : 0) : "");

// ---- payments ----
export const PAYMENTS = "Payments";
export const CONNECT = "Connect Stripe account";
export const CONNECT_SUB = "So members can pay for a level. 5.5% goes to Eleven.";
export const CHANGE = "Change Stripe account";
export const connectedAs = (id) => `Connected${id ? " as " + id : ""}. 5.5% of each payment goes to Eleven.`;
export const CANT_CONNECT = "Stripe can’t be connected on this server yet.";
export const NOT_OPENED = "Stripe couldn’t be opened. Try again.";
export const CONNECTED = "Stripe is connected. You can put a price on a level now.";
export const NOT_CONNECTED = "Stripe wasn’t connected.";
export const HELP = "Other ways to help";
export const DONATIONS = "Donations";
export const DONATIONS_SUB = "One-off payments from members.";
export const CONTRIBUTE = "Contribute";
export const CONTRIBUTE_SUB = "Time, skills and resources.";

// ---- where the pages are, after #admin/levels/ ----
export const NEW_AT = "new", DONATIONS_AT = "donations", CONTRIBUTE_AT = "contribute";
export const levelAt = (id) => "level-" + id;
export const membersAt = (id) => "members-" + id;
export const priceAt = (id) => "price-" + id;
// readAt: which of a level's three pages, and which level.
export function readAt(at) {
  const m = /^(level|members|price)-(.+)$/.exec(at);
  return m ? { page: m[1], id: m[2] } : null;
}
