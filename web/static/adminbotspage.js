// 🤖 adminbotspage.js: Admin's bots. The ones in the space, what each is told,
// and adding one. A bot runs on a computer of the admin's (docs/bots.md); what's
// set here is what it's given when it connects.
import { addBot, botConfig, models, newBotLink, saveBot } from "/static/adminappsbridge.js";
import { botsOf } from "/static/adminappspage.js";
import { fillModelSelect } from "/static/aimodels.js";
import { asker } from "/static/adminask.js";
import { orSay, pick, repaint, row, rows, switchRow } from "/static/adminrows.js";
import { LOAD } from "/static/admintopics.js";
import { FAILED, notJoined } from "/static/adminwords.js";
import { SAVED } from "/static/adminspacewords.js";
import * as A from "/static/adminappswords.js";
import { h } from "/static/dom.js";

const nameOf = (p) => p.name || "Bot";

// ---- the list ----
export function botsPage({ store }) {
  const list = h("div"), box = h("div", null, list);
  const listens = new Map(); // a bot's id → its settings, once they've been read
  let data = null;
  const paint = () => {
    if (!data || !store.got) return;
    const bots = botsOf(data);
    const line = (p) => (!p.joined ? notJoined(p.created_at) : listens.has(p.id) ? (listens.get(p.id) === "name" ? A.BY_NAME : A.MENTION) : null);
    repaint(list, bots.length ? rows(bots.map((p) => row({ href: "#admin/apps/" + A.botAt(p.id), title: nameOf(p), sub: line(p) }))) : h("p", { class: "adminnote" }, A.NO_BOTS),
      store.got.botsEnabled ? rows([row({ href: "#admin/apps/" + A.NEW_BOT, title: A.ADD_BOT })]) : h("p", { class: "adminnote" }, A.BOTS_OFF));
  };
  let on = false;
  const read = async () => {
    await Promise.all(botsOf(data).map(async (p) => {
      const c = await botConfig(p.id);
      if (c) listens.set(p.id, c.listen);
    }));
    paint();
  };
  return {
    box,
    paint: (d) => { const first = on && !data; data = d || data; paint(); if (first && data) read(); },
    show: (here) => { on = here; if (here && data) read(); },
    name: () => "Bots",
    gone: () => false,
  };
}

// fields: what a bot is told, on its own page and when it's added.
function botFields(prefix) {
  const words = (key, label, hint, tag, attrs) => {
    const el = h(tag, { id: `${prefix}-${key}`, "aria-describedby": `${prefix}-${key}-hint`, autocomplete: "off", ...attrs });
    return { el, parts: [h("label", { for: el.id }, label), el, h("p", { class: "adminhint", id: `${prefix}-${key}-hint` }, hint)] };
  };
  const what = words("what", A.WHAT, A.WHAT_HINT, "input", { type: "text", maxlength: "200" });
  const how = words("how", A.HOW, A.HOW_HINT, "textarea", { rows: "4" });
  const knows = words("knows", A.KNOWS, A.KNOWS_HINT, "textarea", { rows: "3" });
  const listed = h("input", { type: "checkbox", role: "switch", checked: true });
  const choices = rows([pick(prefix + "-groups", A.GROUPS, null, [["", A.MENTION], ["name", A.BY_NAME]], ""), pick(prefix + "-model", "Model", null, [["", "Default model"]], ""), switchRow(listed, A.LISTED, A.LISTED_SUB)]);
  const [groups, model] = choices.querySelectorAll("select");
  const read = () => ({
    description: what.el.value.trim(), system_prompt: how.el.value.trim(), docs: knows.el.value.trim(),
    listen: groups.value, model: model.value, available_to_members: listed.checked,
  });
  return {
    parts: [...what.parts, ...how.parts, ...knows.parts, choices], read,
    fill: (c, catalog) => {
      what.el.value = c.description || "";
      how.el.value = c.system_prompt || "";
      knows.el.value = c.docs || "";
      groups.value = c.listen === "name" ? "name" : ""; // "mention" is the same as none
      fillModelSelect(model, catalog, c.model || "");
      listed.checked = !!c.available_to_members;
    },
  };
}

// ---- one bot ----
export function botPage({ bridge, reload, leave }) {
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" }), note = h("p", { class: "adminnote" }), linkBox = h("div", { hidden: true }), acts = h("div");
  const fields = botFields("adminbot"), save = h("button", { type: "submit" }, "Save");
  const form = h("form", { class: "adminform", novalidate: true, hidden: true }, fields.parts, save);
  const again = h("button", { type: "button", class: "secondary", hidden: true, onclick: () => open() }, "Try again");
  const said = h("p", { class: "admindone", role: "status" }); // beside Save, which is a long way down
  const box = h("div", null, done, again, note, linkBox, form, said, h("div", { style: "height:24px" }), acts);
  let data = null, id = "", shown = "", was = null, made = null, turn = 0;
  const { ask, asking, drop } = asker({ acts, done, paint: () => paint() });
  const find = () => data && botsOf(data).find((p) => p.id === id);
  const halfWritten = () => !!was && JSON.stringify(fields.read()) !== JSON.stringify(was);

  // showLink: the secret in it isn't kept, so this is the only time.
  const showLink = (link) => {
    const input = h("input", { type: "text", readonly: true, value: link, "aria-label": "Link for " + nameOf(find()), onfocus: (e) => e.target.select() });
    const how = h("p", { role: "status" });
    linkBox.replaceChildren(h("div", { class: "adminlinkbox" }, h("p", null, A.LINK), input, h("button", { type: "button", onclick: async () => {
      try {
        await navigator.clipboard.writeText(link);
        how.textContent = "Link copied.";
      } catch {
        input.focus();
        how.textContent = "Select the link and copy it.";
      }
    } }, "Copy link"), how));
    linkBox.hidden = false;
  };

  // open reads what it's told now.
  const open = async () => {
    const mine = ++turn, whose = id;
    const unread = (yes) => {
      if (yes) done.textContent = LOAD;
      else if (done.textContent === LOAD) done.textContent = "";
      again.hidden = !yes;
    };
    unread(false);
    const [config, catalog] = await orSay(Promise.all([botConfig(id), models()]), () => id === whose && !was && unread(true));
    // An older read is only better than nothing.
    if (id !== whose || (turn !== mine && (was || !config))) return;
    unread(!config);
    if (!config) return;
    fields.fill(config, catalog);
    was = fields.read();
    form.hidden = false;
  };
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (save.disabled) return;
    const mine = id, now = fields.read(), patch = {};
    for (const key of Object.keys(now)) if (now[key] !== was[key]) patch[key] = now[key];
    said.textContent = "";
    save.disabled = true;
    const ok = !Object.keys(patch).length || (await saveBot(mine, patch));
    save.disabled = false;
    if (id !== mine) return;
    if (ok) was = now;
    said.textContent = ok ? SAVED : FAILED;
    if (document.activeElement === document.body) save.focus(); // being disabled took it away
  };

  let busy = false;
  const paint = () => {
    const p = find();
    if (!p) return;
    note.textContent = p.joined ? "" : notJoined(p.created_at);
    note.hidden = p.joined;
    if (p.joined) linkBox.hidden = true; // it's been used
    else if (made && made.id === shown) { showLink(made.link); made = null; }
    if (asking()) return;
    repaint(acts, rows([
      !p.joined && row({ key: "link", title: A.NEW_LINK, sub: A.NEW_LINK_SUB, onclick: async () => {
        if (busy) return;
        busy = true;
        done.textContent = "";
        const r = await newBotLink(p.id);
        busy = false;
        if (shown !== p.id) return;
        if (!r) { done.textContent = FAILED; await reload(); return done.focus(); } // it may have joined since
        showLink(r.link);
        linkBox.querySelector("button").focus();
      } }),
      row({ key: "remove", title: A.REMOVE_BOT, danger: true, onclick: () => ask("remove", { body: A.removeBot(nameOf(p)), yes: A.REMOVE_BOT, danger: true }, async () => {
        if ((await bridge.removePerson(p.id, false)) !== "ok") return FAILED;
        if (id === p.id) drop();
        await reload(); // which leaves this page, if it's still the one that's open
      }) }),
    ].filter(Boolean)));
  };
  return {
    box, up: { href: "#admin/apps/" + A.BOTS, title: "Bots" },
    paint: (d) => { data = d; paint(); },
    show: (bot) => {
      if (bot === shown) return;
      shown = bot;
      drop();
      linkBox.hidden = true;
      linkBox.replaceChildren();
      said.textContent = "";
      if (!bot || (bot === id && halfWritten())) return paint(); // id stays, and so does what's half-written
      id = bot;
      was = null;
      form.hidden = again.hidden = true;
      done.textContent = "";
      acts.replaceChildren();
      paint();
      open();
    },
    added: (r) => { made = r; }, // its link, kept until this page has shown it
    name: () => { const p = find(); return p ? nameOf(p) : ""; },
    gone: () => !!data && !find(),
  };
}

// ---- a new one ----
export function newBotPage({ store, reload, added }) {
  const name = h("input", { type: "text", id: "adminbot-name", maxlength: "60", autocomplete: "off" });
  const fields = botFields("adminnewbot"), problem = h("p", { class: "admindone", role: "status" }), go = h("button", { type: "submit" }, A.ADD_YES);
  const form = h("form", { class: "adminform", novalidate: true }, h("p", { class: "adminnote" }, A.ADD_INTRO), h("label", { for: name.id }, "Name"), name, fields.parts, problem, go);
  const off = h("p", { class: "adminnote", hidden: true }, A.BOTS_OFF), box = h("div", null, off, form);
  let filled = false;
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (go.disabled) return;
    problem.textContent = name.value.trim() ? "" : A.NEED_NAME;
    if (problem.textContent) return name.focus();
    go.disabled = true;
    const r = await addBot(name.value.trim(), fields.read());
    if (r) await reload();
    go.disabled = false;
    if (!r) { problem.textContent = A.ADD_FAILED; return go.focus(); }
    form.reset();
    filled = false;
    added(r, !box.hidden && box.isConnected);
  };
  return {
    box, up: { href: "#admin/apps/" + A.BOTS, title: "Bots" },
    paint: () => { if (store.got) off.hidden = !(form.hidden = !store.got.botsEnabled); },
    show: async (here) => {
      problem.textContent = "";
      if (!here || filled) return;
      filled = true;
      const catalog = await models();
      if (catalog) fillModelSelect(form.querySelectorAll("select")[1], catalog, form.querySelectorAll("select")[1].value);
      else filled = false;
    },
    name: () => A.ADD_TITLE,
    gone: () => false,
  };
}
