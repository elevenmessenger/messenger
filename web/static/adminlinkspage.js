// 🤖 adminlinkspage.js: Admin's Invites and links. The people asking to join, the
// join links (docs/open-join-links.md) with a page for each, making a new one,
// and who else can invite. A join link can't open anything: someone who uses one
// asks, or is let in, and the space's key reaches them from a member's device
// (joinlinksbridge.js).
import { h } from "/static/dom.js";
import { head, repaint, row, rows } from "/static/adminrows.js";
import { asker } from "/static/adminask.js";
import * as W from "/static/adminwords.js";
import * as L from "/static/adminlinkwords.js";
import { showInviteLink } from "/static/invitelink.js";
import { joinsLabel, openLinkWarning, seatsFullNotice } from "/static/knock.js";

export const ASKING = "asking", NEW = "new"; // in place of a link's id

export const styles = `
.adminpage .adminpick { flex-wrap: wrap; }
.adminpick > .adminrow-text { flex: 1 1 130px; }
.adminpage .adminpick select { flex: none; width: auto; max-width: 100%; min-height: 40px; font-size: 15px; }
.adminpage .adminrow.adminswitch { cursor: pointer; }
.adminpage .adminswitch:has(:focus-visible) { outline: 2px solid var(--ink); outline-offset: -3px; }
.adminasking { padding: 14px 16px; line-height: 1.45; }
.adminpage .adminasking h2 { margin: 0; font-size: 16px; overflow-wrap: anywhere; }
.adminasking h2:focus { outline: none; }
.adminasking p { margin: 4px 0 0; white-space: pre-wrap; overflow-wrap: anywhere; }
.adminasking small { display: block; margin: 4px 0 12px; font-size: 13px; color: var(--muted); }
.adminasking div { display: flex; flex-wrap: wrap; gap: 10px; }
.adminform > label { display: block; margin: 0 4px 6px; font-size: 15px; font-weight: 600; }
.adminpage .adminform > input, .adminpage .adminbyhand { display: block; width: 100%; box-sizing: border-box; margin: 0 0 20px; font-size: 16px; }
.adminpage .adminform .admin-fieldset { margin: 0 0 20px; background: var(--panel); border-radius: 14px; }
.adminpage .adminform .admin-fieldset legend { font-size: 15px; }
`;

// linkStore holds what only these pages need, read when one of them is opened.
// What an admin has just changed is put in it at once, and read again after: if
// that reading fails, the change is still what's shown.
export function linkStore({ bridge, changed }) {
  let turn = 0;
  const store = { got: null, failed: false, read: async () => {
    const mine = ++turn;
    const [got, info] = await Promise.all([bridge.joinLinks(), bridge.groupInfo()]);
    if (mine !== turn) return;
    store.failed = !got || !info;
    if (!store.failed) store.got = { ...got, members: info.userInvites };
    changed();
  }, changed };
  return store;
}

const pick = (key, title, sub, choices, now, onchange) => h("li", null, h("label", { class: "adminrow adminpick" },
  h("span", { class: "adminrow-text" }, title, sub && h("small", null, sub)),
  h("select", { "data-key": key, onchange }, choices.map(([v, words, off]) => h("option", { value: String(v), selected: v === now, disabled: !!off }, words)))));

// Past the paid seats an "anyone with the link" link asks an admin instead.
const seatsNote = ({ seats, links }) => seats && seats.used >= seats.paid && links.some((l) => l.approval === "auto") && h("p", { class: "admin-notice" }, seatsFullNotice(seats.paid));

// ---- the first page ----
export function invitesPage({ bridge, store, qrCanvas }) {
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" });
  const members = h("input", { type: "checkbox", role: "switch", "data-key": "members" });
  let saving = false; // what's read meanwhile may be from before
  members.onchange = async () => {
    const want = members.checked;
    saving = true;
    const ok = await bridge.setUserInvites(want);
    saving = false;
    members.checked = ok ? want : !want;
    if (ok && store.got) store.got.members = want;
    store.read();
    done.textContent = !ok ? W.FAILED : want ? "Members can now invite people." : "Only admins can invite now.";
  };
  let busy = false;
  const inviteAdmin = async () => {
    if (busy) return;
    busy = true;
    done.textContent = "";
    const made = await bridge.createAdminInvite();
    busy = false;
    if (!box.isConnected || box.hidden) return;
    box.querySelector('[data-key="admin"]').focus(); // where the sheet gives it back to
    if (made) return showInviteLink(made.link, "Admin invite", qrCanvas);
    done.textContent = "Couldn't create invite — try again.";
  };
  const list = h("div");
  const box = h("div", null, done, list,
    rows([h("li", null, h("label", { class: "adminrow adminswitch" }, h("span", { class: "adminrow-text" }, L.MEMBERS), h("span", { class: "admin-switch" }, members, h("span", { class: "knob" }))))]),
    rows([row({ key: "admin", title: L.ADMIN, sub: L.ADMIN_SUB, onclick: inviteAdmin })]));
  return {
    box,
    paint: ({ asking }) => {
      const { got } = store;
      if (!saving) members.checked = got.members;
      repaint(list, seatsNote(got),
        rows([row({ href: "#admin/invites/" + ASKING, title: L.ASKING, end: asking.length ? asking.length.toLocaleString() : null })]),
        head(L.LINKS), rows([
          ...got.links.map((l) => row({ href: "#admin/invites/" + l.id, title: l.label, sub: L.linkLine(l), tag: L.stateOf(l) })),
          row({ href: "#admin/invites/" + NEW, title: L.NEW }),
        ]), h("p", { class: "adminnote" }, L.LINKS_FOOT));
    },
  };
}

// ---- asking to join ----
export function askingPage({ bridge, store, reload, redraw }) {
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" }), list = h("div");
  const box = h("div", null, done, list);
  let busy = false, landing = false, data = null;
  const decide = (q, verb, failed) => async () => {
    if (busy) return;
    busy = true;
    done.textContent = "";
    const ok = await bridge.decideJoinRequest(q.id, verb);
    busy = false;
    if (ok) {
      landing = true; // the button goes, so paint puts the focus on what's next
      data.asking = data.asking.filter((x) => x.id !== q.id);
      redraw();
    } else { done.textContent = failed; done.focus(); }
    reload(); // either way: another admin may have answered first
  };
  const paint = (d) => {
    const { asking } = data = d;
    repaint(list, seatsNote(store.got), asking.length ? rows(asking.map((q) => {
      const who = (q.intro && q.intro.name) || "Someone", about = q.intro ? q.intro.note : L.LOCKED;
      return h("li", { class: "adminasking" }, h("h2", { tabindex: "-1" }, who), about && h("p", null, about), h("small", null, L.askedLine(q)),
        h("div", null,
          h("button", { type: "button", "data-key": "in-" + q.id, "aria-label": `Let ${who} in`, onclick: decide(q, "approve", "Couldn't approve. Try again.") }, "Let them in"),
          h("button", { type: "button", class: "secondary", "data-key": "no-" + q.id, "aria-label": `Decline ${who}`, onclick: decide(q, "decline", "Couldn't decline. Try again.") }, "Decline")));
    })) : h("p", { class: "adminnote", tabindex: "-1" }, L.NO_ONE));
    if (landing && !box.hidden) list.querySelector("h2, .adminnote")?.focus();
    landing = false;
  };
  return { box, paint, show: () => { done.textContent = ""; }, name: () => L.ASKING, gone: () => false };
}

// ---- one join link ----
// forget takes out a link that's gone. When there's a new one in its place,
// nothing is shown until it has been read.
function forget(store, id, next) {
  if (next) store.got = null;
  else if (store.got) store.got.links = store.got.links.filter((l) => l.id !== id);
}

export function linkPage({ bridge, store, open }) {
  const about = h("p", { class: "adminnote" }), acts = h("div");
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" });
  const byHand = h("input", { type: "text", class: "adminbyhand", readonly: true, hidden: true, onfocus: () => byHand.select() });
  const box = h("div", null, about, done, byHand, acts);
  let id = "", data = null;
  const { ask, asking, drop } = asker({ acts, done, paint: () => paint() });
  const find = () => store.got && store.got.links.find((l) => l.id === id);
  const say = (words) => { done.textContent = words; };

  // change saves one thing about the link. The list goes back to what it was
  // when that fails. Hands back the line to say, if any.
  const change = async (l, patch) => {
    say("");
    const why = await bridge.updateJoinLink(l.id, patch), now = store.got?.links.find((x) => x.id === l.id);
    if (!why && now) Object.assign(now, patch);
    if (!why) store.changed();
    store.read();
    return !why ? "" : why === "no_bot" ? L.NO_BOT : W.FAILED;
  };
  const picked = (l, patchOf) => async (e) => {
    const el = e.target, was = [...el.options].findIndex((o) => o.defaultSelected);
    const why = await change(l, patchOf(Number(el.value)));
    if (!why) return;
    el.selectedIndex = was;
    if (id === l.id) say(why);
  };
  const who = (l) => async (e) => {
    const el = e.target;
    if (el.value === "manual") {
      const why = await change(l, { approval: "manual" });
      if (why) { el.value = "auto"; say(why); }
      return;
    }
    el.value = "manual"; // until they've said yes
    ask("who", { body: openLinkWarning(store.got.defaultGroups), yes: "Let anyone in" }, async () => {
      const why = await change(l, { approval: "auto" });
      if (why || id !== l.id) return why;
      drop();
      paint();
      acts.querySelector('[data-key="who"]')?.focus();
    });
  };
  const copy = (l) => async () => {
    try {
      await navigator.clipboard.writeText(l.url);
      byHand.hidden = true;
      say("Link copied.");
    } catch {
      byHand.hidden = false;
      byHand.value = l.url;
      byHand.setAttribute("aria-label", "Link for " + l.label);
      byHand.focus();
      say("Select the link and copy it.");
    }
  };
  // Only the address: the link's name is for admins.
  const share = (l) => () => navigator.share({ url: l.url }).catch(() => {});
  const ends = (l, verb, failed, to) => async () => {
    const r = await bridge.joinLinkAction(l.id, verb);
    if (!r) return failed;
    const here = id === l.id;
    if (here) drop();
    forget(store, l.id, to(r));
    if (here) open(to(r));
    store.changed(); // the list, without it
    store.read();
  };

  const paint = () => {
    const l = find();
    if (!l || !data) return;
    about.textContent = [L.stateOf(l), joinsLabel(l.joins, l.max_joins)].filter(Boolean).join(". ");
    if (asking()) return; // never over a question that's being answered
    const auto = l.approval === "auto", blocked = !auto && !!store.got.autoBlocked;
    const lately = store.got.recent.filter((j) => j.link_id === l.id).map((j) => data.here.find((p) => p.id === j.user_id)).filter(Boolean);
    repaint(acts, rows([
      row({ key: "copy", title: "Copy link", onclick: copy(l) }),
      navigator.share && row({ key: "share", title: L.SHARE, onclick: share(l) }),
    ].filter(Boolean)), rows([
      pick("who", L.WHO, blocked && L.NO_BOT, [["manual", L.ASK_FIRST], ["auto", L.ANYONE, blocked]], l.approval, who(l)),
      pick("many", L.MANY, null, L.manyChoices(l.max_joins), l.max_joins || 0, picked(l, (n) => ({ max_joins: n }))),
      pick("stops", L.STOPS, null, L.stopsChoices(l.expires_at), l.expires_at || 0, picked(l, (ts) => ({ expires_at: ts }))),
    ]), lately.length > 0 && [head(W.LATELY), rows(lately.map((p) => row({ href: "#admin/people/" + p.id, face: { name: p.name, photo: () => bridge.photoOf(p) }, title: p.name, sub: W.joinedLine(p) })))],
    rows([
      row({ key: "pause", title: l.paused ? L.RESUME : L.PAUSE, onclick: async () => {
        const why = await change(l, { paused: !l.paused });
        if (why && id === l.id) say(why);
      } }),
      row({ key: "address", title: L.ADDRESS, sub: L.ADDRESS_SUB, onclick: () => ask("address", { body: `Replace the “${l.label}” link with a new address? The old one stops working.`, yes: L.ADDRESS },
        ends(l, "rotate", "Couldn't replace it. Try again.", (r) => r)) }),
      row({ key: "delete", title: L.DELETE, danger: true, onclick: () => ask("delete", { body: `Delete the “${l.label}” link? It stops working at once.`, yes: L.DELETE, danger: true },
        ends(l, "revoke", "Couldn't delete it. Try again.", () => "")) }),
    ]));
  };
  return {
    box,
    paint: (d) => { data = d; paint(); },
    show: (link) => {
      if (link === id) return;
      id = link;
      drop();
      say("");
      byHand.hidden = true;
      acts.replaceChildren();
      paint();
    },
    name: () => { const l = find(); return l ? l.label : ""; },
    gone: () => !!store.got && !find(),
  };
}

// ---- a new one ----
export function newLinkPage({ bridge, store, open }) {
  const label = h("input", { type: "text", id: "adminlink-name", maxlength: "80", placeholder: "Where you'll share it, e.g. Newsletter", autocomplete: "off" });
  const radio = (value, title, sub) => {
    const input = h("input", { type: "radio", name: "adminlink-who", value, onchange: () => paint() }), about = h("span", { class: "helper-desc" }, sub);
    return { input, about, row: h("label", { class: "admin-radio" }, input, h("span", null, h("strong", null, title), " ", about)) };
  };
  const first = radio("manual", L.ASK_FIRST, "They send their name and a note, and wait for an admin.");
  const anyone = radio("auto", L.ANYONE, "They're in straight away. You'll see each person who joins.");
  first.input.checked = true;
  const warning = h("p", { class: "admin-notice", role: "status", hidden: true });
  const limits = rows([pick("many", L.MANY, null, L.manyChoices(), 0), pick("stops", L.STOPS, null, L.stopsChoices(), 0)]);
  const [many, stops] = limits.querySelectorAll("select");
  const problem = h("p", { class: "admindone", role: "status" });
  const create = h("button", { type: "submit" }, "Create link");
  const box = h("form", { class: "adminform", novalidate: true }, h("label", { for: "adminlink-name" }, "Name for the new link"), label,
    h("fieldset", { class: "admin-fieldset" }, h("legend", null, L.WHO), first.row, anyone.row, warning), limits, problem, create);
  box.onsubmit = async (e) => {
    e.preventDefault();
    if (create.disabled) return;
    problem.textContent = label.value.trim() ? "" : "Give the link a name first.";
    if (problem.textContent) return label.focus();
    create.disabled = true;
    const id = await bridge.createJoinLink({ label: label.value.trim(), approval: anyone.input.checked ? "auto" : "manual", max_joins: Number(many.value), expires_at: Number(stops.value) });
    create.disabled = false;
    if (!id) { problem.textContent = "Couldn't create the link. Try again."; return create.focus(); }
    const here = !box.hidden && box.isConnected;
    box.reset();
    if (here) { forget(store, "", id); open(id); }
    store.read();
  };
  const paint = () => {
    const { got } = store;
    if (!got) return;
    anyone.input.disabled = !!got.autoBlocked;
    if (got.autoBlocked) { first.input.checked = true; anyone.about.textContent = L.NO_BOT_NEW; }
    warning.hidden = !anyone.input.checked;
    warning.textContent = !anyone.input.checked ? "" : openLinkWarning(got.defaultGroups)
      + (got.seats ? ` Your plan has ${got.seats.paid.toLocaleString()} paid ${got.seats.paid === 1 ? "seat" : "seats"}. Past that, this link asks an admin instead.` : "");
  };
  return { box, paint, show: () => { problem.textContent = ""; }, name: () => L.NEW_TITLE, gone: () => false };
}
