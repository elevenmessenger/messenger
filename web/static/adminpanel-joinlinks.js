// 🤖 The Admin panel's "Join links" section (docs/open-join-links.md), split
// out of adminpanel.js along its section seam. render() there hands in the
// shared section kit; this file owns the links list and the request queue.
import { joinsLabel, openLinkWarning, linkJoinLine, seatsFullNotice } from "./knock.js";
import { h } from "./dom.js";

const NO_BOT = "Needs Eleven in this space, to hand new people the key when no admin is around. Turn Eleven on in Features.";

export function joinLinksSection({ bridge, N, section, statusLine, flash }) {
  // ---- Join links (docs/open-join-links.md) ----------------------------------
  // Reusable "ask to join" links and the queue of people who used one. A link
  // can't read anything; a request carries the joiner's name and note sealed
  // to each admin, opened by the shell (bridge.joinRequests). Approving puts
  // them on the roster and the space key reaches them like any new member's.
  const jlSec = section("Join links", "invites");
  const jlDesc = document.createElement("p");
  jlDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  jlDesc.textContent =
    "One link for everyone, for a newsletter, a bio or a poster. You choose whether people get in straight away or wait for you. Either way they can read the groups everyone joins, including what was said before they arrived.";
  jlSec.appendChild(jlDesc);
  // Inline notices (seats full) and the recent-arrivals stream sit above the
  // queue, so an admin sees who came in before who's waiting.
  const notice = h("p", { class: "admin-notice", role: "status" });
  notice.hidden = true;
  jlSec.appendChild(notice);
  const recentList = h("div", { "aria-label": "Recent joins" });
  jlSec.appendChild(recentList);
  let state = { autoBlocked: "", seats: null, defaultGroups: [] };
  const reqList = document.createElement("div");
  reqList.setAttribute("aria-label", "Requests to join");
  jlSec.appendChild(reqList);
  const linkList = document.createElement("div");
  jlSec.appendChild(linkList);
  const jlStatus = statusLine(jlSec);

  const jlWhen = (ts) => new Date(ts * 1000).toLocaleString([], { dateStyle: "medium", timeStyle: "short" });
  const jlButton = (label, cls, onClick, aria) => {
    const b = document.createElement("button");
    b.className = cls;
    b.textContent = label;
    if (aria) b.setAttribute("aria-label", aria);
    b.onclick = onClick;
    return b;
  };
  // Disable a row's buttons while its action runs; re-enable on failure
  // (success repaints the whole section).
  const jlRun = async (row, act, failMsg) => {
    const btns = row.querySelectorAll("button");
    for (const b of btns) b.disabled = true;
    if (await act()) return paintJoinLinks();
    for (const b of btns) b.disabled = false;
    flash(jlStatus, failMsg);
  };

  const buildRequestRow = (q) => {
    const box = document.createElement("div");
    box.className = "admin-report";
    const who = (q.intro && q.intro.name) || "Someone";
    const head = document.createElement("div");
    head.className = "admin-report-head";
    const title = document.createElement("strong");
    title.textContent = `${who} asked to join`;
    const when = document.createElement("span");
    when.className = "admin-report-when";
    when.textContent = jlWhen(q.created_at);
    head.append(title, when);
    box.appendChild(head);
    const words = document.createElement("div");
    words.className = "admin-report-words";
    if (!q.intro) {
      words.textContent = "Their name and note were sealed to the admins at the time, so you can't read them.";
    } else if (q.intro.note) {
      words.textContent = q.intro.note;
    }
    if (words.textContent) box.appendChild(words);
    const by = document.createElement("div");
    by.className = "admin-report-byline";
    by.textContent = q.link_label ? `Via the “${q.link_label}” link` : "Via a join link";
    box.appendChild(by);
    const acts = document.createElement("div");
    acts.className = "admin-report-actions";
    acts.append(
      jlButton("Let them in", "", () => jlRun(box, () => bridge.decideJoinRequest(q.id, "approve"), "Couldn't approve. Try again."), `Let ${who} in`),
      jlButton("Decline", "secondary", () => jlRun(box, () => bridge.decideJoinRequest(q.id, "decline"), "Couldn't decline. Try again."), `Decline ${who}`),
    );
    box.appendChild(acts);
    return box;
  };

  const buildLinkRow = (l) => {
    const box = document.createElement("div");
    box.className = "admin-report";
    const now = Date.now() / 1000;
    // State in words, never colour alone.
    const state = l.paused
      ? "Paused"
      : l.expires_at && now >= l.expires_at
        ? "Expired"
        : l.max_joins && l.joins >= l.max_joins
          ? "Full"
          : "";
    const head = document.createElement("div");
    head.className = "admin-report-head";
    const title = document.createElement("strong");
    title.textContent = l.label + (state ? ` · ${state}` : "");
    const count = document.createElement("span");
    count.className = "admin-report-when";
    count.textContent = joinsLabel(l.joins, l.max_joins);
    head.append(title, count);
    box.appendChild(head);
    const auto = l.approval === "auto";
    box.appendChild(h("div", { class: "admin-report-byline" },
      auto ? "Anyone with the link" : "You let each person in",
      l.expires_at && !state ? ` · stops working ${jlWhen(l.expires_at)}` : ""));
    const urlRow = document.createElement("div");
    urlRow.className = N.cls("row");
    const url = document.createElement("input");
    url.type = "text";
    url.readOnly = true;
    url.value = l.url;
    url.setAttribute("aria-label", `Link for ${l.label}`);
    url.onfocus = () => url.select();
    const copy = jlButton("Copy", "secondary", async () => {
      try {
        await navigator.clipboard.writeText(l.url);
        flash(jlStatus, "Link copied.");
      } catch {
        url.select();
        flash(jlStatus, "Select the link and copy it.");
      }
    }, `Copy the ${l.label} link`);
    urlRow.append(url, copy);
    box.appendChild(urlRow);
    const acts = document.createElement("div");
    acts.className = "admin-report-actions";
    const flip = jlButton(auto ? "Ask first" : "Let anyone in", "secondary", async () => {
      if (!auto && !confirm(openLinkWarning(state.defaultGroups))) return;
      flip.disabled = true;
      const res = await bridge.updateJoinLink(l.id, { approval: auto ? "manual" : "auto" });
      flip.disabled = false;
      if (!res) return paintJoinLinks();
      flash(jlStatus, res === "no_bot" ? NO_BOT : "Couldn't save. Try again.");
    }, auto ? `Make the ${l.label} link ask an admin first` : `Let anyone with the ${l.label} link in`);
    if (!auto && state.autoBlocked) flip.disabled = true;
    acts.append(
      flip,
      jlButton(l.paused ? "Resume" : "Pause", "secondary", () =>
        jlRun(box, async () => (await bridge.updateJoinLink(l.id, { paused: !l.paused })) === "", "Couldn't save. Try again."),
        `${l.paused ? "Resume" : "Pause"} the ${l.label} link`),
      jlButton("New address", "secondary", () => {
        if (!confirm(`Replace the “${l.label}” link with a new address? The old one stops working.`)) return;
        jlRun(box, () => bridge.joinLinkAction(l.id, "rotate"), "Couldn't replace it. Try again.");
      }, `Give the ${l.label} link a new address`),
      jlButton("Delete", "danger", () => {
        if (!confirm(`Delete the “${l.label}” link? It stops working at once.`)) return;
        jlRun(box, () => bridge.joinLinkAction(l.id, "revoke"), "Couldn't delete it. Try again.");
      }, `Delete the ${l.label} link`),
    );
    box.appendChild(acts);
    return box;
  };

  // One arrival through a link: a line the admin can act on, welcome them or
  // remove them if it's not someone who should be there.
  const buildRecentRow = (j) => {
    const who = j.name || "Someone new";
    const box = h("div", { class: "admin-report" },
      h("div", { class: "admin-report-head" },
        h("strong", null, linkJoinLine(j.name, j.link_label)),
        h("span", { class: "admin-report-when" }, jlWhen(j.joined_at))));
    box.appendChild(h("div", { class: "admin-report-actions" },
      jlButton("Say welcome", "", () => bridge.sayWelcome(j.user_id), `Say welcome to ${who}`),
      jlButton("Remove from the space", "danger", () => {
        if (!confirm(`Remove ${who} from the space?`)) return;
        jlRun(box, () => bridge.removeFromSpace(j.user_id), "Couldn't remove them. Try again.");
      }, `Remove ${who} from the space`)));
    return box;
  };

  // New link: a label (who it's for), who gets in, and optional limits.
  const newRow = document.createElement("div");
  newRow.className = `${N.cls("row")} ${N.cls("newlink")}`;
  const newLabel = document.createElement("input");
  newLabel.type = "text";
  newLabel.maxLength = 80;
  newLabel.placeholder = "Where you'll share it, e.g. Newsletter";
  newLabel.setAttribute("aria-label", "Name for the new link");
  const newCap = document.createElement("select");
  newCap.setAttribute("aria-label", "How many people can join with it");
  for (const [v, t] of [["0", "No limit"], ["10", "Up to 10 people"], ["50", "Up to 50 people"], ["100", "Up to 100 people"]]) {
    const o = document.createElement("option");
    o.value = v;
    o.textContent = t;
    newCap.appendChild(o);
  }
  const newExp = document.createElement("select");
  newExp.setAttribute("aria-label", "When the link stops working");
  for (const [v, t] of [["0", "Never expires"], ["1", "For 1 day"], ["7", "For 1 week"], ["30", "For 30 days"]]) {
    const o = document.createElement("option");
    o.value = v;
    o.textContent = t;
    newExp.appendChild(o);
  }
  // Who gets in: asking first stays the default. "Anyone with the link" shows
  // the warning in the space's own terms, and says why when it's off.
  const modeName = "jl-mode-" + Math.random().toString(36).slice(2);
  const radio = (value, title, sub) => {
    const input = h("input", { type: "radio", name: modeName, value });
    const subEl = h("span", { class: "helper-desc" }, sub);
    return { input, subEl, row: h("label", { class: "admin-radio" }, input, h("span", null, h("strong", null, title), " ", subEl)) };
  };
  const askMode = radio("manual", "You let each person in", "They send their name and a note, and wait for an admin.");
  const openMode = radio("auto", "Anyone with the link", "They're in straight away. You'll see each person who joins.");
  askMode.input.checked = true;
  const warn = h("p", { class: "admin-notice" });
  warn.hidden = true;
  const modeBox = h("fieldset", { class: "admin-fieldset" }, h("legend", null, "Who gets in"), askMode.row, openMode.row, warn);
  const paintMode = () => {
    openMode.input.disabled = !!state.autoBlocked;
    if (state.autoBlocked) {
      askMode.input.checked = true;
      openMode.subEl.textContent = NO_BOT;
    }
    const open = openMode.input.checked;
    warn.hidden = !open;
    const seatNote = state.seats
      ? ` Your plan has ${state.seats.paid.toLocaleString()} paid ${state.seats.paid === 1 ? "seat" : "seats"}. Past that, this link asks an admin instead.`
      : "";
    warn.textContent = open ? openLinkWarning(state.defaultGroups) + seatNote : "";
  };
  askMode.input.onchange = paintMode;
  openMode.input.onchange = paintMode;
  const newBtn = jlButton("Create link", "", async () => {
    const label = newLabel.value.trim();
    if (!label) {
      newLabel.focus();
      flash(jlStatus, "Give the link a name first.");
      return;
    }
    const days = Number(newExp.value);
    newBtn.disabled = true;
    const ok = await bridge.createJoinLink({
      label,
      approval: openMode.input.checked ? "auto" : "manual",
      max_joins: Number(newCap.value),
      expires_at: days ? Math.floor(Date.now() / 1000) + days * 86400 : 0,
    });
    newBtn.disabled = false;
    if (!ok) return flash(jlStatus, "Couldn't create the link. Try again.");
    newLabel.value = "";
    askMode.input.checked = true;
    paintJoinLinks();
  });
  newRow.append(newLabel, newCap, newExp, newBtn);
  jlSec.insertBefore(modeBox, jlStatus);
  jlSec.insertBefore(newRow, jlStatus);

  const paintJoinLinks = async () => {
    const [got, requests] = await Promise.all([bridge.joinLinks(), bridge.joinRequests()]);
    reqList.textContent = "";
    linkList.textContent = "";
    recentList.textContent = "";
    if (got === null || requests === null) {
      flash(jlStatus, "Couldn't load join links.");
      return;
    }
    state = got;
    const full = got.seats && got.seats.used >= got.seats.paid && got.links.some((l) => l.approval === "auto");
    notice.hidden = !full;
    notice.textContent = full ? seatsFullNotice(got.seats.paid) : "";
    for (const j of got.recent) recentList.appendChild(buildRecentRow(j));
    for (const q of requests) reqList.appendChild(buildRequestRow(q));
    for (const l of got.links) linkList.appendChild(buildLinkRow(l));
    paintMode();
  };
  paintJoinLinks();
  return paintJoinLinks;
}
