// 🤖 adminreportspage.js: Admin's Reports. The list, open and closed; each
// report's own page, with what was sent and what can be done about it; and the
// list of what admins have done. What was sent is sealed to each admin's own
// key and opened in their browser (peoplebridge.js).
import { h } from "/static/dom.js";
import { avatarFace, head, orSay, repaint, row, rows } from "/static/adminrows.js";
import { asker } from "/static/adminask.js";
import { LOAD, LOG } from "/static/admintopics.js";
import { STOPS } from "/static/adminlevelwords.js";
import * as W from "/static/adminwords.js";
import * as R from "/static/adminreportwords.js";

export const styles = `
.adminseg { display: inline-flex; gap: 2px; margin: 0 0 16px; padding: 3px; border: 1px solid var(--border); border-radius: 12px; background: var(--panel); }
.adminpage .adminseg button { min-height: 38px; padding: 6px 16px; border-radius: 9px; background: none; color: var(--ink); font-size: 15px; font-weight: 400; font-variant-numeric: tabular-nums; }
.adminpage .adminseg button:hover { background: color-mix(in srgb, var(--ink) 6%, transparent); }
.adminpage .adminseg button[aria-pressed="true"] { background: color-mix(in srgb, var(--accent) 18%, transparent); box-shadow: inset 0 0 0 1px var(--accent); font-weight: 600; }
.adminwords { white-space: pre-wrap; }
.adminpage .adminask :is(textarea, select) { display: block; width: 100%; box-sizing: border-box; margin: 0 0 14px; font-size: 16px; }
.adminpage .adminask-problem { color: var(--danger); }
.adminpage .adminask-problem:empty { display: none; }
`;

const newest = (key) => (a, b) => b[key] - a[key];

// ---- the list ----
export function reportsList({ bridge }) {
  let closed = false, data = null;
  const tab = (isClosed) => h("button", { type: "button", onclick: () => { closed = isClosed; paint(); } });
  const openTab = tab(false), closedTab = tab(true);
  const none = h("p", { class: "adminnote", role: "status" }), list = h("div");
  const box = h("div", null, h("p", { class: "adminnote" }, R.INTRO), h("div", { class: "adminseg", role: "group", "aria-label": "Reports" }, openTab, closedTab),
    none, list, rows([row({ href: "#admin/reports/" + LOG, title: R.LOG })]));
  const paint = () => {
    const some = closed ? data.reports.filter((r) => r.status !== "open").sort(newest("resolved_at")) : data.open;
    openTab.textContent = R.openTab(data.open.length);
    closedTab.textContent = R.CLOSED;
    openTab.setAttribute("aria-pressed", String(!closed));
    closedTab.setAttribute("aria-pressed", String(closed));
    none.textContent = some.length ? "" : closed ? R.NONE_CLOSED : R.NONE;
    none.hidden = !!some.length;
    repaint(list, some.length > 0 && rows(some.map((r) => row({
      href: "#admin/reports/" + r.id, face: face(bridge, data, r), title: R.titleOf(r), sub: closed ? R.closedLine(r) : R.fromLine(r),
    }))));
  };
  return { box, paint: (d) => { data = d; paint(); } };
}

const face = (bridge, data, r) => {
  const p = data.all.find((x) => x.id === r.reported_id);
  return { name: r.reported_name, photo: () => p && bridge.photoOf(p) };
};

// ---- one report ----
// What has been done about a report that's still open, because closing it
// failed. It's closed as that when it can be, whichever button is pressed: the
// one that did it may have gone, with the person.
const did = new Map(); // a report's id -> what was done, in order: { action, to }

// redraw paints everything again from what's known, reload reads it first.
export function reportPage({ bridge, reload, redraw }) {
  const who = h("div", { class: "adminwho" }), sent = h("div"), acts = h("div");
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" });
  const box = h("div", null, who, sent, done, acts);
  let data = null, id = "", busy = false, landing = false;
  const { ask, asking, drop } = asker({ acts, done, paint: () => paint() });
  const drafts = new Map(); // a half-written warning, for each report, while Admin is open
  const find = () => data.reports.find((r) => r.id === id);

  // act does something about a report, then closes it as that. Closing it can
  // fail on its own, and pressing the button again mustn't do the thing twice.
  // Without a deed, it's only closed. to is which level, as there can be more.
  const isDone = (r, action, to = "") => (did.get(r.id) || []).some((d) => d.action === action && d.to === to);
  const act = (r, action, deed, which) => async () => {
    const to = which ? which.value : "";
    if (deed && !isDone(r, action, to)) {
      const said = await deed();
      if (said !== true) return said || R.FAIL;
      did.set(r.id, [...(did.get(r.id) || []), { action, to }]);
    }
    // What it was closed as, which isn't always what was asked (peoplebridge.js).
    const as = await bridge.resolveReport(r.id, deed ? action : did.get(r.id)?.at(-1).action || action);
    if (id === r.id) {
      drop();
      landing = true; // paint puts the focus on the line that says it's closed
    }
    if (as) {
      // It is closed, even if nothing can be read again just now.
      did.delete(r.id);
      drafts.delete(r.id);
      const now = data.reports.find((x) => x.id === r.id);
      if (now) Object.assign(now, { status: "resolved", action: as, resolved_at: Date.now() / 1000, resolved_name: data.all.find((p) => p.me)?.name });
      redraw();
      reload();
      return;
    }
    await reload();
    const now = find();
    // Another admin may have closed it first. If it's still open, it failed.
    if (id !== r.id || !now || now.status !== "open") return;
    landing = false;
    paint();
    done.textContent = R.FAIL;
    done.focus();
  };
  const removal = (r, ban) => async () => {
    const said = await bridge.removePerson(r.reported_id, ban);
    return said === "ok" || (said === "last admin" ? W.LAST : R.FAIL);
  };

  const warn = (r) => {
    const words = h("textarea", { rows: "4", "aria-labelledby": "adminask" });
    words.value = drafts.get(r.id) ?? R.WARNING;
    words.oninput = () => drafts.set(r.id, words.value);
    ask("warn", { title: "Warning to " + r.reported_name, yes: R.WARN_SEND, field: words },
      act(r, "warned", async () => !!words.value.trim() && bridge.warnUser(r.reported_id, words.value.trim(), r.id)));
  };
  const level = (r, levels) => {
    const which = h("select", { "aria-labelledby": "adminask" }, levels.map((l) => h("option", { value: l.id }, l.name)));
    // Under the question, while the one chosen is one they pay for.
    const pays = (l) => (l.paying || []).includes(r.reported_id), said = h("span", { role: "status" });
    (which.onchange = () => { said.textContent = pays(levels.find((l) => l.id === which.value)) ? STOPS : ""; })();
    ask("level", { title: "Access level to remove", body: levels.some(pays) && said, yes: "Remove level from " + r.reported_name, danger: true, field: which },
      act(r, "demoted", () => bridge.removeFromLevel(which.value, r.reported_id), which));
  };

  const todo = (r) => {
    // Someone who has gone can't be warned or removed, and nobody does either
    // to themselves here.
    const them = !r.reported_gone && !data.all.some((p) => p.me && p.id === r.reported_id);
    const levels = r.reported_gone ? [] : data.levels.filter((l) => l.members.includes(r.reported_id)), pays = W.paying(levels, r.reported_id);
    const asks = (key, title, sub, words, run) => row({ key, title, sub, danger: true, onclick: () => ask(key, words, run) });
    return [head(R.DO), rows([
      row({ key: "close", title: R.CLOSE, onclick: async () => {
        if (busy) return;
        busy = true;
        try { await act(r, "dismissed")(); } finally { busy = false; }
      } }),
      them && row({ key: "warn", title: R.warn(r.reported_name), onclick: () => warn(r) }),
      them && r.in_group && !isDone(r, "removed_thread") && asks("group", R.fromGroup(r.group_name), null, { body: `Remove ${r.reported_name} from ${r.group_name}?`, yes: R.fromGroup(r.group_name), danger: true },
        act(r, "removed_thread", () => bridge.removeFromThread(r.thread_id, r.reported_id))),
      levels.length > 0 && row({ key: "level", title: R.LEVEL, danger: true, onclick: () => level(r, levels) }),
      them && asks("remove", W.REMOVE, W.REMOVE_SUB, W.ASK.remove(r.reported_name, pays), act(r, "removed_space", removal(r, false))),
      them && asks("ban", W.BAN, W.BAN_SUB, W.ASK.ban(r.reported_name, pays), act(r, "banned", removal(r, true))),
    ].filter(Boolean))];
  };

  const line = (...words) => h("li", null, h("div", { class: "adminrow" }, h("span", { class: "adminrow-text adminwords" }, words)));
  const contents = (r) => {
    if (!r.content) return h("p", { class: "adminnote" }, R.LOCKED);
    const messages = r.content.evidence || [];
    return [
      r.content.text && [head(R.said(r.reporter_name)), rows([line(r.content.text)])],
      messages.length > 0 && [head(R.messages(messages.length)), rows(messages.map((m) => line(h("strong", null, (m.name || r.reported_name) + ": "), m.text || (m.attachments || []).join(", "))))],
    ];
  };

  const paint = () => {
    const r = data && find();
    if (!r || asking()) return; // never over a question that's being answered
    who.replaceChildren(avatarFace(face(bridge, data, r), true), h("p", null, R.fromLine(r)));
    const about = [
      r.reported_count > 1 && row({ href: "#admin/reports", title: W.namedIn(r.reported_count) }),
      r.reporter_count > 1 && row({ key: "often", title: R.often(r.reporter_name, r.reporter_count) }),
      r.invited_by_name && row({ key: "invited", title: "Invited by", end: r.invited_by_name }),
    ].filter(Boolean);
    repaint(sent, contents(r), about.length > 0 && rows(about));
    repaint(acts, r.status === "open" && todo(r));
    if (r.status === "open") return;
    done.textContent = R.closedLine(r);
    if (landing) done.focus();
    landing = false;
  };
  return {
    box,
    paint: (d) => { data = d; paint(); },
    show: (report) => {
      if (report === id) return;
      id = report;
      drop();
      landing = false;
      done.textContent = "";
      for (const part of [who, sent, acts]) part.replaceChildren();
      paint();
    },
    name: () => { const r = data && find(); return r ? R.titleOf(r) : ""; },
    gone: () => !!data && !find(),
  };
}

// ---- what admins have done ----
const A_PAGE = 100; // as many as the server sends at once

export function logPage({ bridge }) {
  const says = h("p", { class: "adminnote", role: "status" }), list = h("div");
  const again = h("button", { type: "button", onclick: () => read() }, "Try again");
  const older = h("button", { type: "button", class: "secondary", onclick: () => read(true) }, "Show older");
  const box = h("div", null, says, list, again, older);
  let on = false, entries = null, more = false, turn = 0;

  const paint = (failed) => {
    says.textContent = failed ? LOAD : entries && !entries.length ? R.LOG_NONE : "";
    says.hidden = !says.textContent;
    again.hidden = !failed || !!entries;
    older.hidden = !entries || !more;
    repaint(list, entries && entries.length > 0 && rows(entries.map((e) => row({ key: String(e.id), title: R.deedLine(e), sub: R.timeOf(e.ts) }))));
  };
  // read gets the latest, or the ones before the last it has. New ones go above
  // what's already here, so someone reading further down keeps their place, and
  // the older ones they've asked for still come.
  async function read(back) {
    const mine = back ? 0 : ++turn, button = back ? older : again, last = back && entries.at(-1).id;
    const got = await orSay(bridge.audit(last || 0), () => on && !entries && paint(true));
    if (!on || (back ? entries.at(-1).id !== last : mine !== turn && (entries || !got))) return;
    if (!got) return paint(!entries || !!back);
    const pressed = document.activeElement === button;
    if (back) {
      const from = got[0];
      entries = entries.concat(got);
      more = got.length >= A_PAGE;
      paint();
      if (pressed && older.hidden && from) focusOn(from.id);
      return;
    }
    const first = entries && entries[0], fresh = first ? got.filter((e) => e.id > first.id) : got;
    if (!first || fresh.length === got.length && got.length >= A_PAGE) {
      entries = got; // the first time, or so many since that some would be missing between
      more = got.length >= A_PAGE;
    } else {
      entries = fresh.concat(entries);
    }
    paint();
    if (pressed && entries[0]) focusOn(entries[0].id);
  }
  const focusOn = (key) => {
    const el = list.querySelector(`[data-key="${key}"]`);
    if (el) { el.tabIndex = -1; el.focus({ preventScroll: true }); }
  };
  paint();
  return {
    box,
    refresh: () => on && read(),
    show: (yes) => {
      if (yes === on) return;
      on = yes;
      if (on) read();
    },
    name: () => R.LOG,
    gone: () => false,
  };
}
