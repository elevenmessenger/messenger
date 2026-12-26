// 🤖 adminlevelspage.js: Admin's Access levels. The levels, a page for each,
// who's in it and what it costs, a new one, and how the space is paid.
import { readLevels, setIn } from "/static/adminlevelsbridge.js";
import { asker } from "/static/adminask.js";
import { avatarFace, head, pick, repaint, row, rows, switchRow } from "/static/adminrows.js";
import { FAILED, NOMATCH } from "/static/adminwords.js";
import { SAVED } from "/static/adminspacewords.js";
import { takeStripe } from "/static/adminway.js";
import * as W from "/static/adminlevelwords.js";
import { renderContributeSettings } from "/static/contribute-ui.js";
import { h } from "/static/dom.js";
import { renderDonationSettings } from "/static/donations-ui.js";

export { readLevels };

// What the Donations and Contribute apps draw themselves, in their own settings
// too: a label around each thing to fill in.
export const styles = `
.adminpage .adminapp form > label { display: block; margin: 0 4px 18px; font-size: 15px; font-weight: 600; line-height: 1.35; }
.adminpage .adminapp form > label > :is(input:not([type=checkbox]), textarea, select) { display: block; width: 100%; box-sizing: border-box; margin: 6px -4px 0; font-size: 16px; font-weight: 400; }
.adminpage .adminapp form > label:has(> [type=checkbox]) { display: flex; flex-direction: row-reverse; justify-content: flex-end; align-items: center; gap: 10px; min-height: 28px; font-weight: 400; }
.adminpage .adminapp button { margin: 0; padding: 10px 18px; border: 0; border-radius: 999px; background: var(--accent); color: var(--accent-ink); font-weight: 600; }
.adminpage .adminapp [type=checkbox] { flex: none; width: 20px; height: 20px; margin: 0; }
.adminpage .adminapp p { margin: 0 4px 18px; font-size: 14px; line-height: 1.45; color: var(--muted); }
.adminpage .adminapp form { max-width: none; margin: 0; padding: 0; }
.adminpage .adminapp h3 { display: none; } /* it's the page's own title */
`;

const at = (place) => "#admin/levels/" + place;
const up = { href: "#admin/levels", title: "Access levels" };
const status = () => h("p", { class: "admindone", role: "status", tabindex: "-1" });

// ---- the list ----
export function levelsPage({ bridge, store }) {
  const done = status(), list = h("div"), box = h("div", null, h("p", { class: "adminnote" }, W.INTRO), done, list);
  let going = false;
  const connect = async () => {
    if (going) return;
    going = true;
    done.textContent = "";
    const r = await bridge.startBillingConnect().catch(() => null);
    going = false;
    if (!r || !r.ok) { done.textContent = W.NOT_OPENED; done.focus(); } // or this tab is on its way to Stripe
  };
  return {
    box,
    paint: () => {
      const { levels, pay, canConnect } = store.got;
      const known = pay.available ? W.connectedAs(pay.account_id) : "";
      repaint(list, !levels.length && h("p", { class: "adminnote" }, W.NONE),
        rows([...levels.map((l) => row({ href: at(W.levelAt(l.id)), title: l.name, sub: l.price_cents > 0 && W.priceLine(l), end: (l.members || []).length.toLocaleString() })),
          row({ href: at(W.NEW_AT), title: W.NEW })]),
        pay.platform && [head(W.PAYMENTS), canConnect ? rows([row({ key: "stripe", title: known ? W.CHANGE : W.CONNECT, sub: known || W.CONNECT_SUB, onclick: connect })])
          : h("p", { class: "adminnote" }, known || W.CANT_CONNECT)],
        head(W.HELP), rows([
          row({ href: at(W.DONATIONS_AT), title: W.DONATIONS, sub: W.DONATIONS_SUB }),
          row({ href: at(W.CONTRIBUTE_AT), title: W.CONTRIBUTE, sub: W.CONTRIBUTE_SUB }),
        ]));
    },
    show: (here) => {
      const back = here ? takeStripe() : null; // how a trip to Stripe ended
      done.textContent = back === null ? "" : back ? W.CONNECTED : W.NOT_CONNECTED;
    },
  };
}

// What a level's three pages have in common.
function aLevel(store) {
  let id = "";
  const find = () => store.got && store.got.levels.find((l) => l.id === id);
  return { find, at: () => id, move: (to) => { id = to; }, gone: () => !!store.got && !find() };
}

// ---- one level ----
export function levelPage({ bridge, store, changed }) {
  const done = status(), notes = h("div"), acts = h("div"), box = h("div", null, done, notes, acts), level = aLevel(store);
  let data = null;
  const { ask, asking, drop } = asker({ acts, done, paint: () => paint() });
  const paint = () => {
    const l = level.find();
    if (!l || !data) return;
    const here = l.members || [], late = here.filter((p) => !(l.have || []).includes(p)).length;
    const mine = data.here.some((p) => p.me && here.includes(p.id));
    const note = (text) => h("p", { class: "adminnote" }, text);
    repaint(notes, l.key_lost ? note(W.LOST) : [late > 0 && note(W.waiting(late)), !mine && note(W.NOT_IN)]);
    if (asking()) return;
    repaint(acts, !l.key_lost && rows([
      row({ href: at(W.membersAt(l.id)), title: W.MEMBERS, end: here.length.toLocaleString() }),
      pick("see", W.SEE, null, W.SEEN_BY, l.visibility || "shown", async (e) => {
        const el = e.target, want = el.value;
        done.textContent = "";
        if (await bridge.setTierPolicy(l.id, want)) return store.read();
        el.value = l.visibility || "shown";
        if (level.at() === l.id) done.textContent = FAILED;
      }),
      store.got.pay.available && row({ href: at(W.priceAt(l.id)), title: W.PRICE, end: W.priceLine(l) }),
    ].filter(Boolean)), rows([row({ key: "delete", title: W.DELETE, danger: true, onclick: () => ask("delete", { body: W.deleteLevel(l.name, W.paidFor(l)), yes: W.DELETE, danger: true }, async () => {
      const r = await bridge.deleteTier(l.id);
      if (r !== 200) return r === 409 ? W.DELETE_NO : FAILED;
      if (level.at() === l.id) drop();
      await changed();
    }) })]));
  };
  return {
    box, up, paint: (d) => { data = d || data; paint(); }, gone: level.gone,
    show: (id) => {
      if (id === level.at()) return;
      level.move(id);
      drop();
      done.textContent = "";
      acts.replaceChildren();
      if (id) paint();
    },
    name: () => (level.find() || {}).name || "",
  };
}

// ---- who's in it ----
export function membersPage({ bridge, store, changed }) {
  const search = h("input", { type: "search", class: "adminsearch", placeholder: W.FIND, "aria-label": W.FIND, autocomplete: "off", oninput: () => paint() });
  const done = status(), none = h("p", { class: "adminnote", role: "status", hidden: true }, NOMATCH), list = h("div"), level = aLevel(store);
  const box = h("div", null, search, done, none, list);
  const wanted = new Map(); // what's been pressed and not heard back about
  let data = null, first = null; // who was in it when the page was opened: they stay at the top
  const { ask, asking, drop } = asker({ acts: list, done, paint: () => paint() });

  const set = async (l, p, into) => {
    wanted.set(p.id, into);
    done.textContent = "";
    paint(); // as pressed, so that a refusal is drawn as a change back
    const ok = await setIn(l.id, p.id, into);
    if (ok) await changed();
    if (level.at() !== l.id) return;
    wanted.delete(p.id);
    if (!ok) done.textContent = FAILED;
    paint();
  };
  const press = (l, p) => (e) => {
    const into = e.target.checked, have = l.have || [];
    const words = into ? "" : W.takeOut(p.name, { only: have.length === 1 && have[0] === p.id, paid: l.price_cents > 0 || (l.paying || []).includes(p.id) });
    if (!words) return set(l, p, into);
    e.target.checked = true;
    ask(p.id, { body: words, yes: W.TAKE_OUT, danger: true }, async () => { drop(); await set(l, p, false); });
  };
  const paint = () => {
    const l = level.find();
    if (!l || !data || asking()) return;
    if (!first) first = new Set(l.members || []);
    const q = search.value.trim().toLowerCase();
    // A bot is never put in a level: that would widen what it can read, and is
    // decided one chat at a time (docs/bots.md).
    const who = data.here.filter((p) => !p.is_agent && (!q || p.name.toLowerCase().includes(q) || p.label.toLowerCase().includes(q)))
      .sort((a, b) => first.has(b.id) - first.has(a.id) || a.name.localeCompare(b.name));
    none.hidden = !!who.length;
    repaint(list, who.length > 0 && rows(who.map((p) => {
      const there = (l.members || []).includes(p.id), on = wanted.has(p.id) ? wanted.get(p.id) : there;
      const input = h("input", { type: "checkbox", role: "switch", "data-key": p.id, checked: on, onchange: press(l, p) });
      return switchRow(input, p.name, p.me ? "You" : there && !(l.have || []).includes(p.id) && W.NO_KEY, { name: p.name || "?", photo: () => bridge.photoOf(p) });
    })));
  };
  return {
    box, paint: (d) => { data = d || data; paint(); }, gone: () => level.gone() || !!(level.find() || {}).key_lost,
    get up() { return { href: at(W.levelAt(level.at())), title: (level.find() || {}).name || "" }; },
    show: (id) => {
      if (id === level.at()) return;
      level.move(id);
      drop();
      first = null;
      wanted.clear();
      search.value = done.textContent = "";
      list.replaceChildren();
      if (id) paint();
    },
    name: () => W.MEMBERS,
  };
}

// ---- what it costs ----
export function pricePage({ bridge, store }) {
  const level = aLevel(store), done = status(), more = h("div");
  const amount = h("input", { type: "text", inputmode: "decimal", id: "adminprice", autocomplete: "off" }), problem = h("p", { class: "admindone", role: "status" });
  const go = h("button", { type: "submit" }, "Save"), choices = h("div");
  const form = h("form", { class: "adminform", novalidate: true }, h("label", { for: amount.id }, W.AMOUNT), amount, choices, h("p", { class: "adminnote" }, W.PRICE_NOTE), problem, go);
  const box = h("div", null, done, form, h("div", { style: "height:24px" }), more);
  let filled = false, busy = false;
  const save = async (price) => {
    const id = level.at();
    const ok = await bridge.setTierPrice(id, price);
    if (ok) await store.read();
    return { ok, here: level.at() === id };
  };
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (go.disabled) return;
    const cents = W.centsIn(amount.value), [currency, interval] = [...choices.querySelectorAll("select")].map((s) => s.value);
    done.textContent = "";
    problem.textContent = cents ? "" : W.BAD_AMOUNT;
    if (!cents) return amount.focus();
    go.disabled = true;
    const { ok, here } = await save({ cents, currency, interval });
    go.disabled = false;
    if (!here) return;
    problem.textContent = ok ? SAVED : W.PRICE_FAILED;
    if (document.activeElement === document.body) go.focus(); // being disabled took it away
  };
  const stop = async () => {
    if (busy) return;
    busy = true;
    done.textContent = "";
    const { ok, here } = await save({ cents: 0 });
    busy = false;
    if (!here) return;
    if (ok) { amount.value = problem.textContent = ""; done.textContent = SAVED; } else done.textContent = FAILED;
    done.focus();
  };
  const paint = () => {
    const l = level.find();
    if (!l) return;
    if (!filled) {
      filled = true;
      amount.value = W.amountOf(l.price_cents);
      choices.replaceChildren(rows([pick("currency", W.CURRENCY, null, W.CURRENCIES, l.currency || "eur"), pick("billed", W.BILLED, null, W.billed(l.interval), l.interval || "month")]));
    }
    repaint(more, l.price_cents > 0 && rows([row({ key: "stop", title: W.STOP, sub: W.STOP_SUB, onclick: stop })]));
  };
  return {
    box, paint, gone: () => level.gone() || !store.got?.pay.available && !!store.got,
    get up() { return { href: at(W.levelAt(level.at())), title: (level.find() || {}).name || "" }; },
    show: (id) => {
      if (id === level.at()) return;
      level.move(id);
      filled = false;
      problem.textContent = done.textContent = "";
      if (id) paint();
    },
    name: () => W.PRICE,
  };
}

// ---- a new one ----
// open goes to its page, in place of this one.
export function newLevelPage({ bridge, changed, open }) {
  const name = h("input", { type: "text", id: "adminlevel-name", maxlength: "60", autocomplete: "off", "aria-describedby": "adminlevel-hint" });
  const problem = h("p", { class: "admindone", role: "status" }), go = h("button", { type: "submit" }, W.NEW_YES);
  const box = h("form", { class: "adminform", novalidate: true }, h("label", { for: name.id }, W.NAME), name, h("p", { class: "adminhint", id: "adminlevel-hint" }, W.NAME_HINT), problem, go);
  box.onsubmit = async (e) => {
    e.preventDefault();
    if (go.disabled) return;
    problem.textContent = name.value.trim() ? "" : W.NEED_NAME;
    if (problem.textContent) return name.focus();
    go.disabled = true;
    const id = await bridge.createTier(name.value.trim());
    if (id) await changed();
    go.disabled = false;
    if (!id) { problem.textContent = W.NEW_FAILED; return go.focus(); }
    const here = !box.hidden && box.isConnected;
    box.reset();
    if (here) open(W.levelAt(id));
  };
  return { box, up, show: () => { problem.textContent = ""; }, name: () => W.NEW_TITLE, gone: () => false };
}

// ---- the Donations and Contribute apps' own settings ----
// Drawn by the apps. They're read again each time, unless something has been
// written and not saved.
const appSettings = (title, draw) => ({ bridge }) => {
  const box = h("div", { class: "adminapp" });
  let written = false;
  box.addEventListener("input", () => { written = true; });
  return {
    box, up,
    show: (here) => { if (here && !written) draw(box, bridge, () => { written = false; }); },
    name: () => title,
    gone: () => false,
  };
};
export const donationsPage = appSettings(W.DONATIONS, renderDonationSettings);
export const contributePage = appSettings(W.CONTRIBUTE, renderContributeSettings);
