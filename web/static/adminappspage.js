// 🤖 adminappspage.js: Admin's Apps and bots. What members can use and make,
// and the apps an admin has installed. The bots are in adminbotspage.js.
import { deleteApp, installApp } from "/static/adminappsbridge.js";
import { asker } from "/static/adminask.js";
import { chevron, head, pick, repaint, row, rows, switchRow } from "/static/adminrows.js";
import { FAILED } from "/static/adminwords.js";
import * as A from "/static/adminappswords.js";
import { openAppThread } from "/static/apps.js";
import { h } from "/static/dom.js";

export const styles = `
.adminpage .adminhint { margin: -14px 4px 20px; font-size: 13px; line-height: 1.4; color: var(--muted); }
.adminpage .adminform textarea.admincode { min-height: 220px; font-family: ui-monospace, monospace; font-size: 14px; }
.adminlinkbox { margin: 0 0 24px; padding: 14px 16px; background: var(--panel); border: 1px solid var(--border); border-radius: 14px; }
.adminlinkbox p { margin: 0 0 12px; font-size: 15px; line-height: 1.45; }
.adminpage .adminlinkbox input { display: block; width: 100%; box-sizing: border-box; margin: 0 0 12px; font-size: 14px; }
`;

const count = (n) => (n ? n.toLocaleString() : "");
export const botsOf = (data) => data.all.filter((p) => p.is_agent && p.kind !== "webhook"); // those have a page of their own

// ---- what the space allows ----
export function appsPage({ bridge, store, installed }) {
  const done = h("p", { class: "admindone", role: "status" }), list = h("div");
  const box = h("div", null, h("p", { class: "adminnote" }, A.INTRO), done, list);
  let data = null;
  const save = async (patch, ones) => {
    done.textContent = "";
    const ok = await bridge.setFeatures(patch);
    if (ok) store.put(ones); else done.textContent = FAILED;
    return ok;
  };
  const onOff = (key, title, on, setting, off) => switchRow(h("input", { type: "checkbox", role: "switch", "data-key": key, checked: on, onchange: async (e) => {
    const el = e.target, want = el.checked;
    if (!(await save({ [setting]: want }, { [key]: want }))) el.checked = !want;
  } }), title, !on && off);

  const paint = () => {
    const { got } = store;
    if (!got || !data) return;
    repaint(list, head(A.EVERYONE), rows([
      onOff("aiEnabled", A.AI, got.aiEnabled, "ai_enabled", A.AI_OFF),
      onOff("appsEnabled", "Apps", got.appsEnabled, "apps_enabled"),
      pick("who", A.WHO, null, [["anyone", A.ANYONE], ["admins", A.ADMINS]], got.spaceInstallsAdmins ? "admins" : "anyone", async (e) => {
        const el = e.target, only = el.value === "admins";
        if (!(await save({ space_installs_admins: only }, { spaceInstallsAdmins: only }))) el.value = only ? "anyone" : "admins";
      }),
    ]), head(A.MAKE), rows([
      onOff("botsEnabled", "Bots", got.botsEnabled, "bots_enabled"),
      onOff("memberAppsEnabled", A.OWN, got.memberAppsEnabled, "member_apps_enabled"),
    ]), head(A.SET_UP), rows([
      row({ href: "#admin/apps/" + A.BOTS, title: "Bots", end: count(botsOf(data).length) }),
      row({ href: "#admin/apps/" + A.APPS, title: A.INSTALLED, end: installed.got && count(installed.got.apps.length) }),
      row({ key: "hooks", title: A.HOOKS, goes: true, onclick: () => openAppThread("webhooks") }),
    ]));
  };
  return { box, paint: (d) => { data = d || data; paint(); }, show: (here) => { done.textContent = ""; if (here) installed.read(); } };
}

// ---- the list of installed ones, and adding to it ----
// open goes to one of these pages, in place of this one.
export function installedPages({ store, open }) {
  // add installs one, and gives back the line to say if it couldn't.
  let fresh = ""; // the one just installed, until its page has said so
  const add = async (name, source, here) => {
    if (!A.validName(name)) return A.BAD_NAME;
    if (!source.trim()) return A.NO_CODE;
    if (!(await installApp(name, source))) return A.NOT_INSTALLED;
    await store.read();
    if (!here()) return "";
    fresh = name;
    open(A.appAt(name));
    return "";
  };
  const up = { href: "#admin/apps/" + A.APPS, title: A.INSTALLED };

  const list = (() => {
    const done = h("p", { class: "admindone", role: "status" }), apps = h("div");
    const file = h("input", { type: "file", accept: ".js,text/javascript", hidden: true });
    const box = h("div", null, h("p", { class: "adminnote" }, A.WARNING), done, apps, file);
    let busy = false;
    file.onchange = async () => {
      const [f] = file.files;
      file.value = "";
      if (!f || busy) return;
      busy = true;
      done.textContent = "Installing…";
      const source = await f.text().catch(() => null);
      const why = source === null ? A.UNREADABLE : await add(A.nameFrom(f.name), source, () => !box.hidden && box.isConnected);
      busy = false;
      done.textContent = why;
    };
    return {
      box,
      paint: () => {
        const all = store.got.apps || [];
        repaint(apps, all.length ? rows(all.map((a) => row({ href: "#admin/apps/" + A.appAt(a.name), title: a.name, sub: A.appLine(a) }))) : h("p", { class: "adminnote" }, A.NO_APPS),
          rows([row({ key: "file", title: A.FROM_FILE, onclick: () => !busy && file.click() }), row({ href: "#admin/apps/" + A.PASTED, title: A.PASTE })]));
      },
      show: () => { if (!busy) done.textContent = ""; },
      name: () => A.INSTALLED,
      gone: () => false,
    };
  })();

  // ---- pasting one in ----
  const paste = (() => {
    const input = h("input", { type: "text", id: "adminapp-name", maxlength: "60", autocomplete: "off", autocapitalize: "off", spellcheck: "false" });
    const code = h("textarea", { id: "adminapp-code", class: "admincode", spellcheck: "false", autocomplete: "off" });
    const problem = h("p", { class: "admindone", role: "status" }), go = h("button", { type: "submit" }, "Install");
    const box = h("form", { class: "adminform", novalidate: true }, h("p", { class: "adminnote" }, A.WARNING),
      h("label", { for: input.id }, A.PASTE_NAME), input, h("label", { for: code.id }, A.PASTE_CODE), code, problem, go);
    box.onsubmit = async (e) => {
      e.preventDefault();
      if (go.disabled) return;
      problem.textContent = "";
      go.disabled = true;
      const here = () => !box.hidden && box.isConnected;
      const why = await add(input.value.trim(), code.value, here);
      go.disabled = false;
      if (!why) return box.reset();
      problem.textContent = why;
      if (here()) (why === A.BAD_NAME ? input : why === A.NO_CODE ? code : go).focus();
    };
    return { box, up, show: () => { problem.textContent = ""; }, name: () => A.PASTE_TITLE, gone: () => false };
  })();

  // ---- one of them ----
  const one = (() => {
    const done = h("p", { class: "admindone", role: "status", tabindex: "-1" }), about = h("p", { class: "adminnote" }), acts = h("div");
    const box = h("div", null, done, about, acts);
    let name = "";
    const find = () => store.got && (store.got.apps || []).find((a) => a.name === name);
    const paint = () => {
      const a = find();
      if (!a) return;
      about.textContent = A.appLine(a) + (a.on_disk ? ". " + A.ON_SERVER : ".");
      if (asking()) return;
      const source = h("li", null, h("a", { class: "adminrow", "data-key": "source", href: `/static/apps-custom/${encodeURIComponent(name)}.js`, target: "_blank", rel: "noopener" }, h("span", { class: "adminrow-text" }, A.SOURCE), chevron()));
      repaint(acts, rows([source]), !a.on_disk && rows([row({ key: "delete", title: A.DELETE, danger: true, onclick: () => ask("delete", { body: A.deleteApp(name), yes: A.DELETE, danger: true }, async () => {
        const was = name;
        if (!(await deleteApp(was))) return A.NOT_DELETED;
        if (name === was) drop();
        store.put({ apps: store.got.apps.filter((a) => a.name !== was) }); // this page has gone, so it's the list now
      }) })]));
    };
    const { ask, asking, drop } = asker({ acts, done, paint });
    return {
      box, up, paint,
      show: (at) => {
        name = at;
        drop();
        done.textContent = name && name === fresh ? A.installed(name) : "";
        fresh = "";
        acts.replaceChildren();
        paint();
      },
      name: () => name,
      gone: () => !!store.got && !find(),
    };
  })();
  return { list, paste, one };
}
