// 🤖 adminserverpage.js: Admin's Server. Updates, for someone who runs their own
// server, a test notification, and the repair for names and photos nobody can
// open any more (#785).
import { h } from "/static/dom.js";
import { head, pick, repaint, row, rows, switchRow } from "/static/adminrows.js";
import { asker } from "/static/adminask.js";
import { FAILED } from "/static/adminwords.js";
import * as S from "/static/adminspacewords.js";

export const REPAIR = "repair"; // the page within this one

export function serverPage({ bridge, store }) {
  const done = h("p", { class: "admindone", role: "status" }), list = h("div");
  const box = h("div", null, done, list);
  const say = (words) => { done.textContent = words; };
  // save: ones is what the page shows once it has worked.
  const save = async (patch, ones) => {
    say("");
    const ok = await bridge.setUpdatePrefs(patch);
    if (ok) store.put(ones); else say(FAILED);
    return ok;
  };
  const onOff = (key, title, now, patch, ones) => switchRow(h("input", { type: "checkbox", role: "switch", "data-key": key, checked: now, onchange: async (e) => {
    const el = e.target, want = el.checked;
    if (!(await save(patch(want), ones(want)))) el.checked = !want;
  } }), title);

  let testing = false;
  const test = async () => {
    if (testing) return;
    testing = true;
    say("");
    const n = await bridge.testPush();
    testing = false;
    say(n === null ? "Couldn't send test" : S.tested(n));
  };

  const updates = ({ update: u, updateAuto, updateDownload, updatePin, updateMajor }) => {
    const version = row({ title: "Version", end: u.build });
    if (window.__entitlement) return [rows([version]), h("p", { class: "adminnote" }, S.HOSTED)];
    if (updatePin) return [rows([version, row({ key: "resume", title: S.RESUME, onclick: async () => {
      if (await save({ update_pin: "" }, { updatePin: "" })) list.querySelector('[data-key="auto"]')?.focus(); // this button has gone
    } })]), h("p", { class: "adminnote" }, S.pinned(updatePin))];
    const next = S.newer(u), major = S.majorOf(u.semver);
    return [rows([
      onOff("auto", S.AUTO, updateAuto, (on) => ({ update_auto: on }), (on) => ({ updateAuto: on })),
      // Only a server that waits to be told what to install needs asking.
      !updateAuto && onOff("download", S.DOWNLOAD, updateDownload, (on) => ({ update_download: on }), (on) => ({ updateDownload: on })),
      major && pick("major", S.MAJOR, null, [["", S.MAJOR_YES], ["wait", S.MAJOR_NO]], updateMajor && "wait", async (e) => {
        const el = e.target, to = el.value && major;
        if (!(await save({ update_major: to }, { updateMajor: to, update: { ...u, major_held: false } }))) el.value = updateMajor && "wait";
      }),
      version,
      next ? row({ title: "New version", end: next }) : u.checked_at && row({ title: "Status", end: "Up to date" }),
    ].filter(Boolean)), next && u.major_held && h("p", { class: "adminnote" }, S.held(next))];
  };

  return {
    box,
    show: () => say(""),
    paint: () => repaint(list, head("Updates"), updates(store.got), head(S.WRONG), rows([
      row({ key: "test", title: S.TEST, sub: S.TEST_SUB, onclick: test }),
      row({ href: "#admin/server/" + REPAIR, title: S.FIX }),
    ])),
  };
}

// ---- names and photos that won't open ----
export function repairPage({ bridge }) {
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" }), acts = h("div");
  const box = h("div", null, h("p", { class: "adminnote" }, S.FIX_INTRO), h("p", { class: "adminnote" }, S.FIX_LOST), h("p", { class: "adminnote" }, S.FIX_GROUPS), done, acts);
  const paint = () => {
    if (asking()) return;
    repaint(acts, rows([row({ key: "fix", title: S.FIX_GO, danger: true, onclick: () => ask("fix", { body: S.FIX_ASK, yes: S.FIX_YES, danger: true }, async () => ({ made: S.FIX_MADE, forgotten: S.FIX_DONE })[await bridge.resetSpaceKey()] || FAILED) })]));
  };
  const { ask, asking, drop } = asker({ acts, done, paint });
  let at = "";
  return { box, show: (id) => { at = id; drop(); done.textContent = ""; paint(); }, name: () => S.FIX, gone: () => at !== REPAIR };
}
