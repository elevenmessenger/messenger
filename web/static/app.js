// 🤖 The Jelly app — one vanilla ES module, no build step (the Eleven rule:
// human-manageable over clever). Everything content-shaped arrives from the
// server as sealed blobs and is opened here with the team private key from
// localStorage; the server only ever supplied structure (ids, timestamps,
// statuses, addresses).

import { api, ApiError, loadSession, saveSession, clearSession } from "./api.js";
import { openSealed, openSealedBytes, sealForPub, sealBytesForPub, wrapWithPassword } from "./crypto.js";
import {
  el, relTime, fullTime, initials, hueOf, countLabel,
  sanitizeEmailHTML, inboxSections, SECTION_TITLES, LABEL_COLORS,
} from "./ui.js";
import { ensureIndex, runSearch, deleteLocalStore, status as indexStatus } from "./search.js";
import { showEmailSetupModal } from "./emailsetup.js";

const session = loadSession();
if (!session) {
  // Remember the deep link so /signin can bring us back to it.
  sessionStorage.setItem("jelly_next", location.pathname + location.search + location.hash);
  location.replace("/signin");
}

const state = {
  boot: null,
  view: { kind: "inbox" }, // kind: inbox|all|sent|archived|spam|trash, label?, mailbox?
  conversations: [],
  openId: null,
  detail: null,
  seq: null,
  search: null, // active query string, or null when browsing a view
};

const $ = (id) => document.getElementById(id);
const opened = new Map(); // sealed-blob → Promise<object|null>

function unseal(sealed) {
  if (!sealed) return Promise.resolve(null);
  if (!opened.has(sealed)) {
    opened.set(sealed, openSealed(session.priv, sealed).catch(() => null));
  }
  return opened.get(sealed);
}

function memberById(id) {
  return (state.boot?.members || []).find((m) => m.id === id) || null;
}
function memberName(id) {
  return memberById(id)?.name || "someone";
}
function labelById(id) {
  return (state.boot?.labels || []).find((l) => l.id === id) || null;
}
function mailboxById(id) {
  return (state.boot?.mailboxes || []).find((m) => m.id === id) || null;
}

const avatarCache = new Map(); // "m:1"/"c:3" → Promise<objectURL|null>

// avatarEl paints initials immediately and swaps in the real avatar (sealed
// upload for members, gravatar proxy for anyone) when it resolves.
function avatarEl(kind, id, name, email) {
  const av = el("div", { class: "avatar", "aria-hidden": "true" }, initials(name, email));
  av.style.background = `hsl(${hueOf(email || name || String(id))} 45% 45%)`;
  if (!id) return av;
  const key = `${kind}:${id}`;
  if (!avatarCache.has(key)) {
    avatarCache.set(key, (async () => {
      const resp = await fetch(`/api/avatars/${kind}/${id}`, {
        headers: { Authorization: "Bearer " + session.token },
      });
      if (!resp.ok) return null;
      let bytes = new Uint8Array(await resp.arrayBuffer());
      if (resp.headers.get("X-Avatar-Sealed") === "1") {
        bytes = await openSealedBytes(session.priv, bytes);
      }
      return URL.createObjectURL(new Blob([bytes]));
    })().catch(() => null));
  }
  avatarCache.get(key).then((url) => {
    if (!url) return;
    const img = el("img", { src: url, alt: "" });
    img.style.cssText = "width:100%;height:100%;border-radius:50%;object-fit:cover";
    av.replaceChildren(img);
    av.style.background = "transparent";
  });
  return av;
}

function die(err) {
  if (err instanceof ApiError && err.status === 401) {
    signOut();
    return;
  }
  console.error(err);
}

// Sign-out deletes the local ciphertext store and sealed index along with the
// session — the index is a cache that dies with the credentials beside it.
async function signOut() {
  clearSession();
  await deleteLocalStore();
  location.replace("/signin");
}

// ---- boot -------------------------------------------------------------------

async function boot() {
  try {
    state.boot = await api.get("/api/boot");
  } catch (err) {
    die(err);
    return;
  }
  // Server-key mode: a token-only sign-in gets the team key from boot.
  if (!session.priv && state.boot.team.priv) {
    session.priv = state.boot.team.priv;
    saveSession(session);
  }
  if (!session.priv) {
    die(new ApiError(401, "sign-in link is missing the team key"));
    return;
  }
  state.seq = state.boot.seq;
  const route = parseRoute();
  if (route.view) state.view = route.view;
  renderSidebar();
  wireSearch();
  await loadList();
  if (route.conv) await openConversation(route.conv, { noPush: true }).catch(() => closeDetail());
  setInterval(pollUpdates, 4000);
  // Build/extend the sealed search index once the inbox is on screen —
  // unless the server can search for us (server-key mode).
  if (!state.boot.server_key) {
    setTimeout(() => ensureIndex(searchCtx()).catch(() => {}), 600);
  }
}

// ---- URL routing -----------------------------------------------------------------
// Every view and conversation has a shareable address: /inbox, /all?label=2,
// /conversations/17#message-93 … The server serves the app shell for all of
// them (main.go); this parses and pushes them as you move around.

function viewPath(v = state.view) {
  const params = new URLSearchParams();
  if (v.label) params.set("label", v.label);
  if (v.mailbox) params.set("mailbox", v.mailbox);
  const q = params.toString();
  return (v.kind === "inbox" && !q ? "/" : "/" + v.kind) + (q ? "?" + q : "");
}

function parseRoute() {
  const conv = location.pathname.match(/^\/conversations\/(\d+)$/);
  if (conv) return { conv: Number(conv[1]) };
  const kind = location.pathname.replace(/^\//, "") || "inbox";
  if (!VIEWS.some(([k]) => k === kind)) return { view: { kind: "inbox" } };
  const params = new URLSearchParams(location.search);
  const view = { kind };
  if (params.get("label")) view.label = Number(params.get("label"));
  if (params.get("mailbox")) view.mailbox = Number(params.get("mailbox"));
  return { view };
}

function syncURL(path, { replace } = {}) {
  if (location.pathname + location.search === path) return;
  history[replace ? "replaceState" : "pushState"]({}, "", path);
}

window.addEventListener("popstate", () => {
  const route = parseRoute();
  if (route.conv) openConversation(route.conv, { noPush: true }).catch(die);
  else setView(route.view, { noPush: true });
});

function searchCtx() {
  return { session, boot: state.boot };
}

async function pollUpdates() {
  try {
    const upd = await api.get("/api/updates?since=" + encodeURIComponent(state.seq || 0));
    const convs = upd.conversations || [];
    if (upd.seq === state.seq || (!convs.length && !upd.boot)) {
      state.seq = upd.seq;
      return;
    }
    state.seq = upd.seq;
    if (upd.boot) await refreshBoot(); // roster/labels/mailboxes/settings moved
    if (state.boot.server_key) {
      if (state.search) doSearch(state.search).catch(() => {});
    } else {
      ensureIndex(searchCtx()).then(() => {
        if (state.search) return doSearch(state.search);
      }).catch(() => {});
    }
    if (!state.search) {
      if (state.view.kind === "activity") await loadActivity();
      else if (convs.length) await loadList();
    }
    // The open conversation reloads ONLY if it is one of the changed ones.
    if (state.openId && convs.includes(state.openId)) {
      await openConversation(state.openId, { silent: true });
    }
  } catch (err) {
    if (err instanceof ApiError && err.status === 401) die(err);
  }
}

// ---- search -------------------------------------------------------------------

function wireSearch() {
  const input = $("search-input");
  let timer;
  input.addEventListener("input", () => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      const q = input.value.trim();
      if (q.length >= 2) doSearch(q).catch(die);
      else if (state.search) clearSearch();
    }, 250);
  });
  input.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      input.value = "";
      clearSearch();
    }
  });
}

function clearSearch() {
  state.search = null;
  $("search-foot").hidden = true;
  loadList().catch(die);
}

async function doSearch(query) {
  state.search = query;

  // Server-key mode: the server holds the key, so it greps everything for
  // us — no local index to build or keep warm.
  if (state.boot.server_key) {
    const res = await api.get("/api/search?q=" + encodeURIComponent(query));
    if (state.search !== query) return; // superseded while in flight
    const groups = (res.groups || []).map((g) => ({
      convId: g.conversation_id,
      subject: g.subject,
      at: g.at,
      hits: g.hits.map((h) => ({
        snippet: { before: h.before, match: h.match, after: h.after },
        who: h.who,
        isNote: h.kind === "note",
      })),
    }));
    renderSearchResults(groups, [],
      `Searched ${countLabel(res.scanned, "item")} server-side in ${res.ms.toLocaleString()} ms.`);
    return;
  }

  const { groups, terms } = await runSearch(searchCtx(), query);
  if (state.search !== query) return; // superseded while decrypting
  renderSearchResults(groups, terms, indexStatus.busy
    ? `Searched ${countLabel(indexStatus.indexed, "indexed item")} — still indexing…`
    : `Searched ${countLabel(indexStatus.indexed, "indexed item")}, all decrypted on this device.`);
}

function renderSearchResults(groups, terms, footText) {
  $("list-title").textContent = "Search";
  $("list-count").textContent = countLabel(groups.length, "conversation");
  const list = $("list");
  list.replaceChildren();
  if (groups.length === 0) {
    list.append(el("div", { class: "empty-note" },
      !state.boot.server_key && indexStatus.busy ? "No matches yet — the index is still building…" : "No matches."));
  }
  for (const g of groups) list.append(renderSearchGroup(g, terms));
  const foot = $("search-foot");
  foot.hidden = false;
  foot.textContent = footText;
}

function renderSearchGroup(g, terms) {
  const top = g.hits[0];
  const snip = el("div", { class: "row-preview" });
  if (top.snippet.match) {
    snip.append(top.snippet.before, el("mark", {}, top.snippet.match), top.snippet.after);
  } else {
    snip.append(top.snippet.before);
  }
  const av = el("div", { class: "avatar", "aria-hidden": "true" }, initials(top.who, ""));
  av.style.background = `hsl(${hueOf(top.who || g.subject)} 45% 45%)`;
  const chips = [];
  if (top.isNote) chips.push(el("span", { class: "chip assignee-chip" }, "note"));
  if (g.hits.length > 1) chips.push(el("span", { class: "chip assignee-chip" }, countLabel(g.hits.length, "match", "matches")));
  return el("button", {
    class: "row",
    role: "listitem",
    onclick: () => openConversation(g.convId),
  },
    av,
    el("div", { class: "row-main" },
      el("div", { class: "row-top" }, el("span", { class: "row-who" }, top.who || "—")),
      el("div", { class: "row-subject" }, g.subject),
      snip,
    ),
    el("div", { class: "row-side" },
      el("span", { class: "row-time" }, relTime(g.at)),
      el("div", { class: "row-chips" }, chips),
    ),
  );
}

// ---- sidebar ------------------------------------------------------------------

const VIEWS = [
  ["inbox", "Inbox"], ["all", "All Mail"], ["sent", "Sent"], ["snoozed", "Snoozed"],
  ["archived", "Archived"], ["spam", "Spam"], ["trash", "Trash"], ["activity", "Activity"],
];

function sideItem(label, current, onclick, extra) {
  return el("button", { class: "side-item", "aria-current": current ? "true" : "false", onclick }, extra, el("span", { class: "label-text" }, label));
}

function replaceChildrenClean(node, ...children) {
  node.replaceChildren(...children.filter(Boolean));
}

async function devDeliver() {
  // With a conversation open, offer a threaded reply into it.
  if (state.openId) {
    const convID = state.openId;
    const close = modal("Deliver a test email",
      el("div", { class: "list-row" },
        el("span", { class: "grow" }, "Reply into the open conversation"),
        el("button", { class: "action", onclick: async () => {
          await api.post("/api/dev/deliver", { conversation_id: convID });
          close();
          await openConversation(convID, { silent: true });
          await loadList();
        } }, "Deliver")),
      el("div", { class: "list-row" },
        el("span", { class: "grow" }, "Brand-new conversation from a random sender"),
        el("button", { class: "action", onclick: async () => {
          const res = await api.post("/api/dev/deliver", {});
          close();
          await loadList();
          await openConversation(res.conversation_id);
        } }, "Deliver")));
    return;
  }
  const res = await api.post("/api/dev/deliver", {});
  await loadList();
  await openConversation(res.conversation_id);
}

function renderSidebar() {
  const views = $("views");
  views.replaceChildren(
    ...VIEWS.map(([kind, label]) =>
      sideItem(label, state.view.kind === kind && !state.view.label && !state.view.mailbox, () => setView({ kind }))
    )
  );

  const isAdmin = state.boot.me.role === "admin" || state.boot.me.role === "owner";
  const boxes = $("side-mailboxes");
  const mailboxes = state.boot.mailboxes || [];
  boxes.replaceChildren(
    el("p", { class: "side-title" }, "Mailboxes",
      isAdmin ? el("button", { class: "ghost side-manage", "aria-label": "Manage mailboxes", onclick: showMailboxesModal }, "＋") : ""),
    ...mailboxes.map((mb) =>
      sideItem(mb.name, state.view.mailbox === mb.id, () => setView({ kind: "inbox", mailbox: mb.id }))
    )
  );

  const labels = $("side-labels");
  labels.replaceChildren(
    el("p", { class: "side-title" }, "Labels"),
    ...(state.boot.labels || []).map((l) =>
      sideItem(l.name, state.view.label === l.id, () => setView({ kind: "all", label: l.id }),
        el("span", { class: `chip label-${l.color}`, "aria-hidden": "true" }, "●"))
    )
  );

  replaceChildrenClean($("side-foot"),
    state.boot.dev ? sideItem("⚡ Deliver test email", false, devDeliver) : null,
    sideItem("New conversation", false, showComposeModal),
    sideItem("Rules", false, showRulesModal),
    sideItem("Email setup", false, showEmailSetupModal),
    sideItem("Settings", false, showSettingsModal),
    sideItem("Labels…", false, showLabelsModal),
    sideItem("Members", false, showMembersModal),
    sideItem("Profile", false, showProfileModal),
    sideItem("✨ Jelly look", false, () => setLook("jelly")),
    sideItem(`Sign out (${state.boot.me.name})`, false, signOut)
  );
}

function setView(v, opts = {}) {
  state.view = v;
  state.openId = null;
  state.composer = null;
  state.search = null;
  document.body.classList.remove("conv-open");
  if (!opts.noPush) syncURL(viewPath(v));
  $("search-input").value = "";
  $("topbar-search").value = "";
  $("search-foot").hidden = true;
  $("detail").hidden = true;
  $("detail-empty").hidden = false;
  renderSidebar();
  loadList().catch(die);
}

// ---- conversation list ----------------------------------------------------------

function viewQuery() {
  const v = state.view;
  const params = new URLSearchParams();
  params.set("view", v.kind);
  if (v.label) params.set("label", v.label);
  if (v.mailbox) params.set("mailbox", v.mailbox);
  return params.toString();
}

function viewTitle() {
  const v = state.view;
  if (v.label) return labelById(v.label)?.name || "Label";
  if (v.mailbox) return mailboxById(v.mailbox)?.name || "Mailbox";
  return VIEWS.find(([k]) => k === v.kind)?.[1] || "Inbox";
}

async function loadList() {
  if (state.search) return; // an active search owns the list pane
  if (state.view.kind === "activity") return loadActivity();
  const { conversations } = await api.get("/api/conversations?" + viewQuery());
  state.conversations = conversations;
  $("list-title").textContent = viewTitle();
  $("list-count").textContent = countLabel(conversations.length, "conversation");

  // Open every sealed subject/preview/name up front, then render in one pass.
  await Promise.all(conversations.map(async (c) => {
    c._subject = (await unseal(c.subject_sealed))?.subject || "(no subject)";
    c._preview = (await unseal(c.preview_sealed))?.text || "";
    c._who = c.contact ? ((await unseal(c.contact.name_sealed))?.name || c.contact.email) : "";
  }));

  const list = $("list");
  list.replaceChildren();
  if (conversations.length === 0) {
    list.append(el("div", { class: "empty-note" }, "Nothing here."));
    return;
  }
  if (state.view.kind === "inbox") {
    const sections = inboxSections(conversations, state.boot.me.id);
    for (const key of ["brand_new", "yours", "unclaimed", "not_yours"]) {
      const rows = sections[key];
      if (!rows.length) continue;
      list.append(el("div", { class: "section-head" }, `${SECTION_TITLES[key]} · ${rows.length.toLocaleString()}`));
      rows.forEach((c) => list.append(renderRow(c)));
    }
  } else {
    conversations.forEach((c) => list.append(renderRow(c)));
  }
}

function renderRow(c) {
  const me = state.boot.me.id;
  const chips = [];
  for (const lid of c.label_ids || []) {
    const l = labelById(lid);
    if (l) chips.push(el("span", { class: `chip label-${l.color}` }, l.name));
  }
  for (const mid of c.assignee_ids || []) {
    chips.push(el("span", { class: "chip assignee-chip", title: "Assigned" }, memberName(mid)));
  }
  if (c.messages_count > 1) {
    chips.push(el("span", { class: "chip count-chip", title: countLabel(c.messages_count - 1, "reply", "replies") },
      `💬 ${(c.messages_count - 1).toLocaleString()}`));
  }
  const quickAct = (fn) => (e) => { e.stopPropagation(); fn().then(loadList).catch(die); };
  const quick = el("div", { class: "row-actions", "aria-label": "Quick actions" },
    (c.assignee_ids || []).includes(me) ? null
      : el("button", { class: "action", onclick: quickAct(() => api.post(`/api/conversations/${c.id}/assign`, { member_id: me, on: true })) }, "I got this"),
    el("button", { class: "action", onclick: quickAct(() => api.post(`/api/conversations/${c.id}/status`, { status: "archived" })) }, "Archive"),
  );
  const av = avatarEl("c", c.contact?.id, c._who, c.contact?.email);
  // A div, not a button: the quick actions nest real buttons inside it.
  const row = el("div", {
    class: "row" + (c.unread ? " unread" : ""),
    role: "listitem",
    tabindex: "0",
    dataset: { id: c.id }, // keyboard cursor (j/k) walks these
    "aria-current": state.openId === c.id ? "true" : "false",
    onclick: () => openConversation(c.id).catch(die),
    onkeydown: (e) => {
      if (e.key === "Enter" || e.key === " ") {
        e.preventDefault();
        e.stopPropagation();
        openConversation(c.id).catch(die);
      }
    },
  },
    av,
    el("div", { class: "row-main" },
      el("div", { class: "row-top" }, el("span", { class: "row-who" }, c._who || "—")),
      el("div", { class: "row-subject" }, c._subject),
      el("div", { class: "row-preview" }, c._preview),
    ),
    el("div", { class: "row-side" },
      el("span", { class: "row-time" }, relTime(c.last_message_at)),
      el("div", { class: "row-chips" }, chips),
    ),
    quick,
  );
  return row;
}

// ---- conversation detail ---------------------------------------------------------

async function openConversation(id, opts = {}) {
  const data = await api.get(`/api/conversations/${id}`);
  state.openId = id;
  state.detail = data;
  document.body.classList.add("conv-open");
  if (!opts.silent) {
    if (!opts.noPush) syncURL(`/conversations/${id}`);
    api.post(`/api/conversations/${id}/read`).catch(() => {});
    const c = state.conversations.find((x) => x.id === id);
    if (c) c.unread = false;
    await loadList(); // repaint selection + unread state
  }
  await renderDetail(opts);
}

function rowSummary() {
  return state.conversations.find((x) => x.id === state.openId) ||
    { assignee_ids: [], label_ids: [], ignored_by_me: false };
}

async function renderDetail(opts = {}) {
  const { conversation, messages, comments, activities, contacts } = state.detail;
  $("detail-empty").hidden = true;
  const detail = $("detail");
  detail.hidden = false;
  // Jelly look scrolls the whole conversation as one document; classic
  // scrolls the timeline under a pinned composer. Preserve the reading
  // position across silent (polling) rebuilds instead of yanking to the end.
  const scroller = document.body.classList.contains("jelly-look") ? detail : $("timeline");
  const keepScroll = opts.silent ? scroller.scrollTop : null;

  const subject = (await unseal(conversation.subject_sealed))?.subject || "(no subject)";
  const summary = rowSummary();
  const me = state.boot.me;
  const assignedToMe = (summary.assignee_ids || []).includes(me.id);

  const head = $("detail-head");
  head.replaceChildren(
    el("button", { class: "ghost back-btn", onclick: closeDetail }, "← Back"),
    el("h2", { class: "detail-subject" }, subject),
    el("div", { class: "detail-meta" },
      el("span", { class: "status-badge" },
        conversation.status === "snoozed" && conversation.snoozed_until
          ? `snoozed until ${fullTime(conversation.snoozed_until)}`
          : conversation.status),
      ...(summary.label_ids || []).map((lid) => {
        const l = labelById(lid);
        return l ? el("span", { class: `chip label-${l.color}` }, l.name) : null;
      }),
      ...(summary.assignee_ids || []).map((mid) => el("span", { class: "chip assignee-chip" }, memberName(mid))),
    ),
    el("div", { class: "actions" },
      el("button", {
        class: "action", "aria-pressed": assignedToMe ? "true" : "false",
        onclick: () => act(`assign`, { member_id: me.id, on: !assignedToMe }),
      }, assignedToMe ? "✓ Got this" : "I got this"),
      el("button", { class: "action", onclick: showAssignModal }, "Assign…"),
      el("button", { class: "action", onclick: showLabelPicker }, "Label…"),
      ((summary.assignee_ids || []).length === 0 || summary.ignored_by_me)
        ? el("button", {
            class: "action", "aria-pressed": summary.ignored_by_me ? "true" : "false",
            title: "File this under Unassigned for you instead of Brand new — someone else's to pick up",
            onclick: () => act("ignore", { on: !summary.ignored_by_me }),
          }, "Not mine")
        : null,
      conversation.status === "open"
        ? el("button", { class: "action", onclick: () => act("status", { status: "archived" }) }, "Archive")
        : el("button", { class: "action", onclick: () => act("status", { status: "open" }) }, "Reopen"),
      conversation.status === "open"
        ? el("button", { class: "action", onclick: showSnoozeModal }, "Snooze…")
        : null,
      state.boot.team.support_pub
        ? el("button", { class: "action", onclick: () => showSupportShareModal(subject) }, "Share with support…")
        : null,
      el("button", { class: "action", onclick: () => act("status", { status: "spam" }) }, "Spam"),
      el("button", { class: "action", onclick: () => act("status", { status: "trash" }) }, "Trash"),
    ),
  );

  // Timeline: messages + notes + activity lines, merged chronologically.
  const items = [
    ...messages.map((m) => ({ at: m.sent_at, kind: "message", m })),
    ...comments.map((c) => ({ at: c.created_at, kind: "note", c })),
    ...activities.filter((a) => describeActivity(a)).map((a) => ({ at: a.created_at, kind: "activity", a })),
  ].sort((x, y) => x.at - y.at);

  const timeline = $("timeline");
  timeline.replaceChildren();
  for (const item of items) {
    if (item.kind === "message") timeline.append(await renderMessage(item.m, contacts));
    else if (item.kind === "note") timeline.append(await renderNote(item.c));
    else timeline.append(el("div", { class: "activity-line" },
      el("span", { class: "tl-icon", "aria-hidden": "true" }, ACTIVITY_ICONS[item.a.kind] || "•"),
      describeActivity(item.a) + " · " + relTime(item.a.created_at)));
  }
  // Jelly's quiet reassurance line under the thread.
  timeline.append(el("div", { class: "follow-note" },
    assignedToMe ? "This one’s yours — replies land back here." : "You’re following along."));

  // A #message-N / #note-N deep link lands on its card; otherwise, newest last.
  const anchored = /^#(message|note)-\d+$/.test(location.hash) && !opts.silent
    ? timeline.querySelector(location.hash) : null;
  if (anchored) {
    anchored.scrollIntoView({ block: "center" });
    anchored.classList.add("anchored");
    setTimeout(() => anchored.classList.remove("anchored"), 2500);
  } else if (keepScroll != null) {
    scroller.scrollTop = keepScroll;
  } else {
    scroller.scrollTop = scroller.scrollHeight;
  }

  if (!opts.silent || !$("composer").hasChildNodes()) {
    renderComposer(subject, messages, contacts);
  }
}

async function renderMessage(m, contacts) {
  const body = await unseal(m.sealed);
  const who = m.inbound
    ? ((body?.from?.name) || contacts?.[m.contact_id]?.email || "unknown sender")
    : (m.autoresponse ? "Autoresponder" : `${memberName(m.member_id)}`);
  const detailLine = body
    ? `${body.from?.email || ""}${body.to?.length ? " → " + body.to.map((t) => t.email).join(", ") : ""}`
    : "";
  const headAv = m.inbound
    ? (m.contact_id ? avatarEl("c", m.contact_id, who, contacts?.[m.contact_id]?.email) : null)
    : (m.member_id ? avatarEl("m", m.member_id, who, memberById(m.member_id)?.email) : null);
  const card = el("div", { class: "msg-card" + (m.inbound ? "" : " outbound"), id: `message-${m.id}` },
    el("div", { class: "msg-head" },
      headAv ? el("span", { class: "head-av" }, headAv) : null,
      el("span", { class: "msg-who" }, who),
      m.autoresponse ? el("span", { class: "chip assignee-chip" }, "auto") : null,
      el("span", { class: "msg-detail" }, detailLine),
      el("span", { class: "msg-time", title: fullTime(m.sent_at) }, relTime(m.sent_at)),
      copyLinkButton(`message-${m.id}`),
    ),
  );
  const bodyEl = el("div", { class: "msg-body" });
  if (!body) {
    bodyEl.append(el("em", {}, "Unable to decrypt this message with your team key."));
  } else if (body.html) {
    const { html, blockedImages } = sanitizeEmailHTML(body.html);
    const iframe = el("iframe", { sandbox: "allow-same-origin", title: "Email content" });
    iframe.srcdoc = `<!doctype html><meta charset="utf-8"><base target="_blank"><style>body{font:14px/1.45 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;margin:8px;color:#222}</style>${html}`;
    iframe.addEventListener("load", () => {
      try {
        iframe.style.height = Math.min(1200, iframe.contentDocument.body.scrollHeight + 24) + "px";
      } catch {}
    });
    bodyEl.append(iframe);
    if (blockedImages > 0) {
      card.append(el("div", { class: "msg-note" }, `${countLabel(blockedImages, "remote image")} blocked`));
    }
  } else {
    const pre = el("div", {}, body.text || "");
    pre.style.whiteSpace = "pre-wrap";
    bodyEl.append(pre);
  }
  card.append(bodyEl);
  if (body?.attachments?.length) {
    card.append(el("div", { class: "attach-strip" },
      ...body.attachments.map((a) =>
        el("button", { class: "attach", onclick: () => downloadAttachment(a) },
          `📎 ${a.name || "attachment"} (${Math.max(1, Math.round(a.size / 1024)).toLocaleString()} KB)`))));
  }
  return card;
}

async function downloadAttachment(a) {
  const sealed = await api.bytes(`/api/attachments/${a.id}`);
  const bytes = await openSealedBytes(session.priv, sealed);
  const url = URL.createObjectURL(new Blob([bytes], { type: a.mime || "application/octet-stream" }));
  const link = el("a", { href: url, download: a.name || "attachment" });
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

async function renderNote(c) {
  const body = await unseal(c.sealed);
  return el("div", { class: "note-card", id: `note-${c.id}` },
    el("div", { class: "note-head" },
      el("span", { class: "head-av" }, avatarEl("m", c.member_id, memberName(c.member_id), memberById(c.member_id)?.email)),
      el("span", { class: "note-who" }, memberName(c.member_id)),
      el("span", {}, "internal note"),
      el("span", { class: "note-time", title: fullTime(c.created_at) }, relTime(c.created_at)),
      copyLinkButton(`note-${c.id}`),
    ),
    el("div", { class: "note-body" }, body?.text || "(unreadable)"),
  );
}

// copyLinkButton — an out-of-band-shareable address for one message or note.
// The link carries no secrets: whoever follows it still needs a session.
function copyLinkButton(anchor) {
  const btn = el("button", { class: "ghost copy-link", title: "Copy link", "aria-label": "Copy link" }, "🔗");
  btn.addEventListener("click", async () => {
    const url = `${location.origin}/conversations/${state.openId}#${anchor}`;
    try {
      await navigator.clipboard.writeText(url);
      btn.textContent = "✓";
    } catch {
      prompt("Copy this link:", url); // clipboard blocked (http, permissions)
      btn.textContent = "🔗";
      return;
    }
    setTimeout(() => { btn.textContent = "🔗"; }, 1200);
  });
  return btn;
}

// Rail glyphs for the timeline's activity events (Jelly's little icons).
const ACTIVITY_ICONS = {
  claimed: "✋", unclaimed: "🫳", assigned: "👤", unassigned: "👤",
  labeled: "🏷️", unlabeled: "🏷️", archived: "🗄", reopened: "↩",
  trashed: "🗑", marked_spam: "🚫", ignored: "🙈", moved_mailbox: "📦",
  snoozed: "💤", unsnoozed: "⏰", autoresponse_sent: "🤖",
  message_auto_forwarded: "➡", contact_blocked: "⛔", send_failed: "⚠️",
  shared_with_support: "🛟", support_share_revoked: "🛟",
};

function describeActivity(a) {
  const meta = (() => { try { return JSON.parse(a.meta || "{}"); } catch { return {}; } })();
  // Actorless events come from ingest-time machinery (rules, imports).
  const actor = a.actor_id ? memberName(a.actor_id) : (meta.rule_id ? "A rule" : "Jelly");
  switch (a.kind) {
    case "claimed": return `${actor} got this`;
    case "assigned": return `${actor} assigned this to ${memberName(a.object_id)}`;
    case "unassigned": return `${actor} unassigned ${memberName(a.object_id)}`;
    case "unclaimed": return `${actor} let this go`;
    case "labeled": return `${actor} added ${labelById(a.object_id)?.name || "a label"}`;
    case "unlabeled": return `${actor} removed ${labelById(a.object_id)?.name || "a label"}`;
    case "archived": return `${actor} archived this`;
    case "reopened": return actor ? `${actor} reopened this` : "Reopened by a new message";
    case "trashed": return `${actor} moved this to trash`;
    case "marked_spam": return `${actor} marked this as spam`;
    case "ignored": return `${actor} said “not mine”`;
    case "moved_mailbox": return `${actor} moved this to ${mailboxById(a.object_id)?.name || "a mailbox"}`;
    case "snoozed": return `${actor} snoozed this${meta.until ? " until " + fullTime(meta.until) : ""}`;
    case "unsnoozed": return "Snooze ended";
    case "autoresponse_sent": return "Autoresponse sent";
    case "message_auto_forwarded": return `A rule forwarded this to ${meta.forward_to || "an address"}`;
    case "contact_blocked": return `${actor} blocked the sender`;
    case "shared_with_support": return `${actor} shared this conversation with support${meta.expires_at ? " until " + fullTime(meta.expires_at) : ""}`;
    case "support_share_revoked": return `${actor} revoked a support share`;
    default: return null; // message events render as cards
  }
}

const FEED_ONLY_KINDS = {
  received_new_message: () => "New conversation received",
  received_reply: () => "New reply received",
  message_sent: (a) => `${memberName(a.actor_id)} started a conversation`,
  reply_sent: (a) => `${memberName(a.actor_id)} replied`,
  comment_added: (a) => `${memberName(a.actor_id)} commented`,
};

async function loadActivity() {
  const { activities, conversations } = await api.get("/api/activity?limit=150");
  $("list-title").textContent = "Activity";
  $("list-count").textContent = countLabel(activities.length, "event");
  // Decrypt the touched conversations' subjects up front.
  const subjects = {};
  await Promise.all(Object.entries(conversations).map(async ([id, sealed]) => {
    subjects[id] = (await unseal(sealed))?.subject || "(no subject)";
  }));
  const list = $("list");
  list.replaceChildren();
  if (!activities.length) {
    list.append(el("div", { class: "empty-note" }, "Nothing has happened yet."));
    return;
  }
  let lastDay = "";
  for (const a of activities) {
    const day = new Date(a.created_at).toLocaleDateString(undefined, { weekday: "long", month: "short", day: "numeric" });
    if (day !== lastDay) {
      lastDay = day;
      list.append(el("div", { class: "section-head" }, day));
    }
    const text = describeActivity(a) || FEED_ONLY_KINDS[a.kind]?.(a) || a.kind.replace(/_/g, " ");
    const who = a.actor_id ? memberName(a.actor_id) : "Jelly";
    const av = a.actor_id
      ? avatarEl("m", a.actor_id, who, memberById(a.actor_id)?.email)
      : el("div", { class: "avatar", "aria-hidden": "true" }, "J");
    list.append(el("button", {
      class: "row activity-row",
      role: "listitem",
      onclick: () => openConversation(a.conversation_id),
    },
      av,
      el("div", { class: "row-main" },
        el("div", { class: "row-subject" }, text),
        el("div", { class: "row-preview" }, subjects[a.conversation_id] || ""),
      ),
      el("div", { class: "row-side" },
        el("span", { class: "row-time", title: fullTime(a.created_at) }, relTime(a.created_at)),
      ),
    ));
  }
}

async function act(action, body) {
  try {
    await api.post(`/api/conversations/${state.openId}/${action}`, body);
    await loadList();
    await openConversation(state.openId, { silent: true });
  } catch (err) {
    die(err);
  }
}

// ---- composer -----------------------------------------------------------------

function textToHTML(text) {
  const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  return text.split(/\n{2,}/).map((p) => `<p>${esc(p).replace(/\n/g, "<br>")}</p>`).join("");
}

function renderComposer(subject, messages, contacts) {
  const composer = $("composer");
  composer.classList.remove("note-mode", "reply-mode", "expanded");
  const lastInbound = [...messages].reverse().find((m) => m.inbound);
  const defaultTo = lastInbound ? (contacts?.[lastInbound.contact_id]?.email || "") : "";
  const addrs = state.boot.account_addresses || [];
  const convID = state.openId;
  let draftTimer;

  // In the Jelly look the expanded composer joins the thread as a peer: your
  // avatar on the rail, the form in a bubble. Classic hides the avatar and
  // renders the bubble flat.
  const meAv = () => el("span", { class: "composer-av", "aria-hidden": "true" },
    avatarEl("m", state.boot.me.id, state.boot.me.name, state.boot.me.email));
  const discardBtn = (collapse) =>
    el("button", { class: "ghost discard", onclick: collapse }, "Discard ", el("kbd", {}, "Esc"));

  // Collapsed state — Jelly's two affordances: the muted "chat with your
  // team" pill and the primary Reply pill, each with its hotkey badge.
  function collapse() {
    composer.classList.remove("note-mode", "reply-mode", "expanded");
    composer.replaceChildren(el("div", { class: "composer-collapsed" },
      el("button", { class: "pill comment-pill", onclick: expandComment },
        "💬 Chat with your team…", el("kbd", {}, "C")),
      el("button", { class: "pill reply-pill", onclick: expandReply },
        "↩ Reply", el("kbd", {}, "R")),
    ));
  }

  function expandComment() {
    composer.classList.remove("reply-mode");
    composer.classList.add("note-mode", "expanded");
    const text = el("textarea", {
      placeholder: "Add an internal comment — only your team sees this (sealed before upload)",
      "aria-label": "Internal comment",
    });
    const status = el("span", { class: "compose-hint", role: "status" });
    const addBtn = el("button", { class: "primary" }, "💬 Add internal comment");
    addBtn.addEventListener("click", async () => {
      const value = text.value.trim();
      if (!value) return;
      addBtn.disabled = true;
      try {
        const sealed = await sealForPub(state.boot.team.pub, { text: value });
        await api.post(`/api/conversations/${convID}/comments`, { sealed });
        await openConversation(convID, { silent: true });
        collapse();
        await loadList();
      } catch (err) {
        status.textContent = "Failed: " + err.message;
        addBtn.disabled = false;
      }
    });
    text.addEventListener("keydown", (e) => { if (e.key === "Escape") { e.stopPropagation(); collapse(); } });
    composer.replaceChildren(meAv(), el("div", { class: "composer-bubble" },
      el("div", { class: "composer-head" },
        el("strong", {}, "Internal comment"),
        el("span", { class: "compose-hint" }, "sealed in this browser — never plaintext on the wire"),
        el("button", { class: "ghost", onclick: collapse, "aria-label": "Cancel" }, "✕")),
      text,
      el("div", { class: "compose-foot" }, addBtn, status, discardBtn(collapse))));
    text.focus();
  }

  function expandReply(prefill) {
    composer.classList.remove("note-mode");
    composer.classList.add("reply-mode", "expanded");
    const fromSel = el("select", { "aria-label": "Send as" },
      ...addrs.map((a) => el("option", { value: a.id }, `${a.name ? a.name + " " : ""}<${a.email}>`)));
    const toInput = el("input", { type: "text", value: prefill?.to ?? defaultTo, placeholder: "to@example.com", "aria-label": "To" });
    const text = el("textarea", { placeholder: "Write a reply…", "aria-label": "Reply" });
    if (prefill?.text) text.value = prefill.text;
    const sendBtn = el("button", { class: "primary" }, "Send");
    const archiveSend = el("button", { class: "action" }, "Send + archive");
    const status = el("span", { class: "compose-hint", role: "status" });
    const hint = el("span", { class: "compose-hint" },
      state.boot.relay ? "" : "Outbound relay is off (no Postmark token) — replies are stored, not emailed.");

    text.addEventListener("input", () => {
      clearTimeout(draftTimer);
      draftTimer = setTimeout(async () => {
        try {
          const value = text.value.trim();
          const sealed = value ? await sealForPub(state.boot.team.pub, { to: toInput.value, text: text.value }) : "";
          await api.post(`/api/conversations/${convID}/draft`, { sealed });
        } catch {}
      }, 1200);
    });
    text.addEventListener("keydown", (e) => { if (e.key === "Escape") { e.stopPropagation(); collapse(); } });

    async function submit(archive) {
      const value = text.value.trim();
      if (!value) return;
      const to = toInput.value.split(",").map((s) => s.trim()).filter(Boolean).map((email) => ({ email }));
      if (!to.length) {
        status.textContent = "Add a recipient.";
        return;
      }
      const addr = addrs.find((a) => a.id === Number(fromSel.value)) || addrs[0];
      if (!addr) {
        status.textContent = "No account address to send from.";
        return;
      }
      sendBtn.disabled = archiveSend.disabled = true;
      status.textContent = "";
      try {
        let html = textToHTML(value);
        const sig = (await unseal(state.boot.me.signature_sealed))?.html;
        if (sig) html += `<p>--</p><p>${sig}</p>`;
        const replySubject = subject.startsWith("Re:") ? subject : "Re: " + subject;
        const payload = {
          subject: replySubject,
          from: { email: addr.email, name: `${state.boot.me.name} (${addr.name || state.boot.team.name})` },
          to, text: value, html,
        };
        const sealed = await sealForPub(state.boot.team.pub, payload);
        clearTimeout(draftTimer);
        const resp = await api.post(`/api/conversations/${convID}/reply`, {
          from_address_id: addr.id, to, subject: replySubject, text: value, html, sealed, archive: !!archive,
          undo_ms: UNDO_WINDOW_MS,
        });
        if (resp.pending_id) {
          // Held on the server for the undo window; nothing stored yet.
          showUndoBar({ id: resp.pending_id, sendAt: resp.send_at, convID,
            restore: { to: toInput.value, text: value } });
          collapse();
        } else {
          await loadList();
          await openConversation(convID, { silent: true });
          collapse();
        }
      } catch (err) {
        status.textContent = "Failed: " + err.message;
        sendBtn.disabled = archiveSend.disabled = false;
      }
    }
    sendBtn.addEventListener("click", () => submit(false));
    archiveSend.addEventListener("click", () => submit(true));

    composer.replaceChildren(meAv(), el("div", { class: "composer-bubble" },
      el("div", { class: "composer-head" },
        el("strong", {}, "Reply"),
        el("button", { class: "ghost", onclick: collapse, "aria-label": "Cancel reply" }, "✕")),
      el("div", { class: "compose-row" },
        el("label", {}, "From"), fromSel, el("label", {}, "To"), toInput),
      text,
      el("div", { class: "compose-foot" }, sendBtn, archiveSend, status, hint, discardBtn(collapse))));
    text.focus();
  }

  // Hooks for keyboard shortcuts (R / C) and draft restore.
  state.composer = { expandReply, expandComment, collapse };

  collapse();
  // A saved draft reopens the reply composer where you left it.
  api.get(`/api/conversations/${convID}/draft`).then(async (d) => {
    if (!d.sealed || state.openId !== convID) return;
    const draft = await unseal(d.sealed);
    if (draft?.text) expandReply({ to: draft.to, text: draft.text });
  }).catch(() => {});
}

// ---- undo send ------------------------------------------------------------------
// Replies are held server-side for a short window (send.go's pending map);
// this toast counts it down and can cancel it, restoring the text into the
// composer. Z is the shortcut, like Jelly.

const UNDO_WINDOW_MS = 10_000;
let undoState = null; // { id, convID, restore, bar, timer }

function dismissUndoBar() {
  if (!undoState) return;
  clearTimeout(undoState.timer);
  undoState.bar.remove();
  undoState = null;
}

function showUndoBar({ id, sendAt, convID, restore }) {
  dismissUndoBar();
  const label = el("span", { role: "status" }, "Sending…");
  const bar = el("div", { class: "undo-bar" }, label,
    el("button", { class: "primary", onclick: undoSend }, "Undo ", el("kbd", {}, "Z")));
  document.body.append(bar);
  undoState = { id, convID, restore, bar, timer: 0 };
  (function tick() {
    if (!undoState || undoState.id !== id) return;
    const left = Math.ceil((sendAt - Date.now()) / 1000);
    if (left <= 0) {
      // The window lapsed; the server has relayed and stored it by now.
      dismissUndoBar();
      loadList().catch(() => {});
      if (state.openId === convID) openConversation(convID, { silent: true }).catch(() => {});
      return;
    }
    label.textContent = `Sending in ${countLabel(left, "second")}…`;
    undoState.timer = setTimeout(tick, 250);
  })();
}

async function undoSend() {
  if (!undoState) return;
  const { id, convID, restore } = undoState;
  dismissUndoBar();
  try {
    await api.post(`/api/pending/${id}/unsend`);
    if (state.openId === convID) state.composer?.expandReply(restore);
  } catch {
    // Too late — it already went; show the sent message instead.
    loadList().catch(() => {});
    if (state.openId === convID) openConversation(convID, { silent: true }).catch(() => {});
  }
}

// ---- modals -------------------------------------------------------------------

function modal(title, ...content) {
  const root = $("modal-root");
  const close = () => root.replaceChildren();
  const scrim = el("div", { class: "modal-scrim", onclick: (e) => { if (e.target === scrim) close(); } },
    el("div", { class: "modal", role: "dialog", "aria-label": title },
      el("button", { class: "ghost modal-close", "aria-label": "Close", onclick: close }, "✕"),
      el("h2", {}, title),
      ...content.filter(Boolean)));
  root.replaceChildren(scrim);
  scrim.querySelector(".modal-close").focus();
  return close;
}

function showAssignModal() {
  const summary = rowSummary();
  const close = modal("Assign to…",
    ...state.boot.members.filter((m) => m.active && m.kind !== "api").map((m) => {
      const on = (summary.assignee_ids || []).includes(m.id);
      return el("div", { class: "list-row" },
        el("span", { class: "grow" }, m.name, el("span", { class: "muted" }, `  ${m.email}`)),
        el("button", {
          class: "action", "aria-pressed": on ? "true" : "false", onclick: async () => {
            await act("assign", { member_id: m.id, on: !on });
            close();
          },
        }, on ? "Unassign" : "Assign"),
      );
    }));
}

function showLabelPicker() {
  const summary = rowSummary();
  const close = modal("Labels",
    ...state.boot.labels.map((l) => {
      const on = (summary.label_ids || []).includes(l.id);
      return el("div", { class: "list-row" },
        el("span", { class: `chip label-${l.color}` }, l.name),
        el("span", { class: "grow" }),
        el("button", {
          class: "action", "aria-pressed": on ? "true" : "false", onclick: async () => {
            await act("labels", { label_id: l.id, on: !on });
            close();
          },
        }, on ? "Remove" : "Add"),
      );
    }),
    el("p", { class: "inline-note" }, "Manage the label set from the sidebar → Labels…"));
}

function showLabelsModal() {
  let color = "gray";
  const name = el("input", { type: "text", placeholder: "Label name", "aria-label": "Label name" });
  const swatches = el("div", { class: "swatches" },
    ...LABEL_COLORS.map((c) => el("button", {
      class: `swatch label-${c}`, "aria-label": "colour " + c, "aria-pressed": c === color ? "true" : "false",
      onclick: (e) => {
        color = c;
        for (const s of swatches.children) s.setAttribute("aria-pressed", "false");
        e.currentTarget.setAttribute("aria-pressed", "true");
      },
    })));
  const status = el("p", { class: "inline-note", role: "status" });
  modal("Labels",
    ...state.boot.labels.map((l) =>
      el("div", { class: "list-row" },
        el("span", { class: `chip label-${l.color}` }, l.name),
        el("span", { class: "grow" }),
        el("button", {
          class: "ghost danger", onclick: async () => {
            await api.post(`/api/labels/${l.id}`, { deleted: true });
            await refreshBoot();
            showLabelsModal();
          },
        }, "Delete"),
      )),
    el("h3", {}, "New label"),
    el("div", { class: "form-row" }, name),
    swatches,
    el("div", { class: "form-row" },
      el("button", {
        class: "primary", onclick: async () => {
          if (!name.value.trim()) return;
          try {
            await api.post("/api/labels", { name: name.value.trim(), color });
            await refreshBoot();
            showLabelsModal();
          } catch (err) { status.textContent = err.message; }
        },
      }, "Create label")),
    status);
}

const CRITERIA = [
  ["from_address", "From address"], ["to_address", "To address"], ["cc_bcc_address", "Cc/Bcc address"],
  ["any_address", "Any address"], ["subject_contains", "Subject"], ["body_contains", "Body"],
  ["anywhere_contains", "Anywhere"],
];

async function showRulesModal() {
  const { rules } = await api.get("/api/rules");
  const conds = [];
  const condsBox = el("div", {});
  function addCondRow() {
    const type = el("select", { "aria-label": "Condition field" }, ...CRITERIA.map(([v, t]) => el("option", { value: v }, t)));
    const mode = el("select", { "aria-label": "Match mode" },
      el("option", { value: "contains" }, "contains"),
      el("option", { value: "regex" }, "matches regex"));
    const value = el("input", { type: "text", placeholder: "value", "aria-label": "Condition value" });
    conds.push({ type, mode, value });
    condsBox.append(el("div", { class: "cond-row" }, type, mode, value));
  }
  addCondRow();

  const desc = el("input", { type: "text", placeholder: "Rule description", "aria-label": "Description" });
  const operator = el("select", { "aria-label": "Condition operator" },
    el("option", { value: "all_conditions" }, "all conditions match"),
    el("option", { value: "any_conditions" }, "any condition matches"));
  const labelSel = el("select", { "aria-label": "Label action" }, el("option", { value: "0" }, "— no label —"),
    ...state.boot.labels.map((l) => el("option", { value: l.id }, "add label: " + l.name)));
  const assignSel = el("select", { "aria-label": "Assign action" }, el("option", { value: "0" }, "— no assignment —"),
    ...state.boot.members.filter((m) => m.active && m.kind !== "api").map((m) => el("option", { value: m.id }, "assign to: " + m.name)));
  const mailboxSel = el("select", { "aria-label": "Mailbox action" }, el("option", { value: "0" }, "— keep mailbox —"),
    ...state.boot.mailboxes.map((mb) => el("option", { value: mb.id }, "move to: " + mb.name)));
  const archiveCb = el("input", { type: "checkbox" });
  const spamCb = el("input", { type: "checkbox" });
  const blockCb = el("input", { type: "checkbox" });
  const forwardTo = el("input", { type: "text", placeholder: "forward to address (optional)", "aria-label": "Forward to" });
  const status = el("p", { class: "inline-note", role: "status" });

  function describeRule(r) {
    const parts = (r.conditions || []).map((c) => `${c.criteria_type.replace(/_/g, " ")} ${c.match_mode} “${c.criteria_value}”`);
    const actions = [];
    if (r.action_add_label_id) actions.push("label " + (labelById(r.action_add_label_id)?.name || "?"));
    if (r.action_assign_member_id) actions.push("assign " + memberName(r.action_assign_member_id));
    if (r.action_mailbox_id) actions.push("move to " + (mailboxById(r.action_mailbox_id)?.name || "?"));
    if (r.action_archive) actions.push("archive");
    if (r.forward_to) actions.push("forward to " + r.forward_to);
    if (r.action_mark_spam) actions.push("mark spam" + (r.block_contact ? " + block sender" : ""));
    return `${parts.join(r.condition_operator === "any_conditions" ? " OR " : " AND ")} → ${actions.join(", ")}`;
  }

  modal("Rules",
    el("p", { class: "inline-note" },
      "Rules run on the server as mail arrives — the one moment it can read a message — so rule definitions are the one piece of workflow the server stores in the clear."),
    ...(rules.length ? rules.map((r) =>
      el("div", { class: "list-row" },
        el("span", { class: "grow" },
          el("strong", {}, r.description || "Rule " + r.id),
          el("div", { class: "muted" }, describeRule(r))),
        el("button", {
          class: "action", "aria-pressed": r.active ? "true" : "false", onclick: async () => {
            await api.post(`/api/rules/${r.id}`, { active: !r.active });
            showRulesModal();
          },
        }, r.active ? "On" : "Off"),
        el("button", {
          class: "ghost danger", onclick: async () => {
            await api.del(`/api/rules/${r.id}`);
            showRulesModal();
          },
        }, "Delete"),
      )) : [el("p", { class: "muted" }, "No rules yet.")]),
    el("h3", {}, "New rule"),
    el("div", { class: "form-row" }, desc, operator),
    condsBox,
    el("div", { class: "form-row" }, el("button", { class: "ghost", onclick: addCondRow }, "+ condition")),
    el("div", { class: "form-row" }, labelSel, assignSel),
    el("div", { class: "form-row" }, mailboxSel,
      el("label", {}, archiveCb, " archive"), el("label", {}, spamCb, " mark as spam"),
      el("label", {}, blockCb, " block sender")),
    el("div", { class: "form-row" }, forwardTo),
    el("div", { class: "form-row" },
      el("button", {
        class: "primary", onclick: async () => {
          const conditions = conds
            .map((c) => ({ criteria_type: c.type.value, criteria_value: c.value.value.trim(), match_mode: c.mode.value }))
            .filter((c) => c.criteria_value);
          try {
            await api.post("/api/rules", {
              description: desc.value.trim(),
              condition_operator: operator.value,
              conditions,
              action_add_label_id: Number(labelSel.value),
              action_assign_member_id: Number(assignSel.value),
              action_mailbox_id: Number(mailboxSel.value),
              replace_default_mailbox: Number(mailboxSel.value) > 0,
              action_archive: archiveCb.checked,
              action_mark_spam: spamCb.checked,
              block_contact: blockCb.checked,
              forward_to: forwardTo.value.trim(),
            });
            showRulesModal();
          } catch (err) { status.textContent = err.message; }
        },
      }, "Create rule")),
    status);
}

function showSnoozeModal() {
  const nineAM = (daysAhead) => {
    const d = new Date();
    d.setDate(d.getDate() + daysAhead);
    d.setHours(9, 0, 0, 0);
    return d.getTime();
  };
  const nextMonday = () => {
    const d = new Date();
    const days = ((8 - d.getDay()) % 7) || 7;
    return nineAM(days);
  };
  const options = [
    ["Later today", Date.now() + 3 * 3_600_000],
    ["Tomorrow morning", nineAM(1)],
    ["Next week", nextMonday()],
  ];
  const close = modal("Snooze until…",
    ...options.map(([label, until]) =>
      el("div", { class: "list-row" },
        el("span", { class: "grow" }, label),
        el("span", { class: "muted" }, fullTime(until)),
        el("button", { class: "action", onclick: async () => {
          await act("snooze", { until });
          close();
        } }, "Snooze"),
      )),
    el("p", { class: "inline-note" }, "Snoozed conversations leave the inbox and come back on their own — or sooner, if the contact replies."));
}

function showComposeModal() {
  const addrs = state.boot.account_addresses || [];
  const fromSel = el("select", { "aria-label": "Send as" },
    ...addrs.map((a) => el("option", { value: a.id }, `${a.name ? a.name + " " : ""}<${a.email}>`)));
  const toInput = el("input", { type: "text", placeholder: "to@example.com", "aria-label": "To" });
  const subjectInput = el("input", { type: "text", placeholder: "Subject", "aria-label": "Subject" });
  const text = el("textarea", { placeholder: "Write your message…", "aria-label": "Message", rows: "8" });
  text.style.width = "100%";
  const status = el("p", { class: "inline-note", role: "status" });
  const send = el("button", { class: "primary" }, "Send");
  send.addEventListener("click", async () => {
    const to = toInput.value.split(",").map((s) => s.trim()).filter(Boolean).map((email) => ({ email }));
    const subject = subjectInput.value.trim();
    const value = text.value.trim();
    const addr = addrs.find((a) => a.id === Number(fromSel.value)) || addrs[0];
    if (!to.length || !subject || !value || !addr) {
      status.textContent = "Recipient, subject, and message are all required.";
      return;
    }
    send.disabled = true;
    try {
      let html = textToHTML(value);
      const sig = (await unseal(state.boot.me.signature_sealed))?.html;
      if (sig) html += `<p>--</p><p>${sig}</p>`;
      const sealed = await sealForPub(state.boot.team.pub, {
        subject,
        from: { email: addr.email, name: `${state.boot.me.name} (${addr.name || state.boot.team.name})` },
        to, text: value, html,
      });
      const res = await api.post("/api/conversations", {
        from_address_id: addr.id, to, subject, text: value, html, sealed,
      });
      close();
      await loadList();
      await openConversation(res.id);
    } catch (err) {
      status.textContent = "Failed: " + err.message;
      send.disabled = false;
    }
  });
  const close = modal("New conversation",
    el("div", { class: "form-row" }, el("span", { class: "muted" }, "From"), fromSel),
    el("div", { class: "form-row" }, el("span", { class: "muted" }, "To"), toInput),
    el("div", { class: "form-row" }, subjectInput),
    text,
    el("div", { class: "form-row" }, send,
      state.boot.relay ? null : el("span", { class: "muted" }, "Relay is off — this will be stored, not emailed.")),
    status);
  subjectInput.style.flex = toInput.style.flex = "1";
}

async function showSettingsModal() {
  const settings = await api.get("/api/settings");
  const teamName = el("input", { type: "text", value: settings.team_name || state.boot.team.name, "aria-label": "Team name" });
  const newAddrEmail = el("input", { type: "email", placeholder: "orders@yourteam.com" });
  const newAddrName = el("input", { type: "text", placeholder: "Display name (Orders)" });
  const enabled = el("input", { type: "checkbox" });
  enabled.checked = settings.autoresponder_enabled;
  const subject = el("input", { type: "text", placeholder: "Autoresponse subject (default: Re: their subject)", value: settings.autoresponder_subject || "" });
  const body = el("textarea", { rows: "4", placeholder: "Thanks for getting in touch — we'll reply within a day." });
  body.value = settings.autoresponder_body || "";
  body.style.width = "100%";
  const threshold = el("input", { type: "number", step: "0.5", min: "0.5", value: String(settings.spam_threshold) });
  threshold.style.width = "5em";
  const status = el("p", { class: "inline-note", role: "status" });
  modal("Team settings",
    el("h3", {}, "Team"),
    el("div", { class: "form-row" }, el("span", { class: "muted" }, "Name"), teamName),
    el("h3", {}, "Account addresses"),
    el("p", { class: "inline-note" }, "The From identities replies can send as."),
    ...(state.boot.account_addresses || []).map((a) => {
      const rename = el("input", { type: "text", value: a.name, "aria-label": `Display name for ${a.email}` });
      rename.addEventListener("change", async () => {
        await api.post(`/api/account-addresses/${a.id}`, { name: rename.value });
        await refreshBoot();
      });
      return el("div", { class: "list-row" },
        el("span", { class: "grow" }, a.email),
        rename,
        el("button", { class: "ghost danger", "aria-label": `Delete ${a.email}`, onclick: async () => {
          try {
            await api.post(`/api/account-addresses/${a.id}`, { delete: true });
            await refreshBoot();
            showSettingsModal();
          } catch (err) { alert(err.message); }
        } }, "Delete"));
    }),
    el("div", { class: "form-row" }, newAddrEmail, newAddrName,
      el("button", { class: "action", onclick: async () => {
        if (!newAddrEmail.value.includes("@")) return;
        await api.post("/api/account-addresses", { email: newAddrEmail.value.trim(), name: newAddrName.value.trim() });
        await refreshBoot();
        showSettingsModal();
      } }, "Add address")),
    el("h3", {}, "Autoresponder"),
    el("p", { class: "inline-note" },
      "The template is one of the few things the server stores readable: it has to compose and send the reply on its own when mail arrives. Sent autoresponses are sealed like any other message."),
    el("div", { class: "form-row" }, el("label", {}, enabled, " reply automatically to new conversations")),
    el("div", { class: "form-row" }, subject),
    body,
    el("h3", {}, "Spam"),
    el("div", { class: "form-row" },
      el("label", {}, "Mark as spam when the upstream filter score reaches "), threshold),
    el("h3", {}, "API tokens"),
    el("p", { class: "inline-note" },
      "An API credential is two halves: a bearer token (member-grade access, shown once below) and the team private key, which only this browser can provide — the server never has it. Client libraries for Go/JS/Python/Ruby live in the repo's clients/ directory."),
    await apiTokensSection(),
    el("div", { class: "form-row" },
      el("button", { class: "primary", onclick: async () => {
        try {
          await api.post("/api/settings", {
            team_name: teamName.value.trim(),
            autoresponder_enabled: enabled.checked,
            autoresponder_subject: subject.value,
            autoresponder_body: body.value,
            spam_threshold: Number(threshold.value) || undefined,
          });
          status.textContent = "Saved.";
        } catch (err) {
          status.textContent = err.status === 401 ? "Only admins can change team settings." : "Failed: " + err.message;
        }
      } }, "Save settings")),
    status);
  subject.style.flex = "1";
}

// apiTokensSection — the API-token block inside team settings: list, create
// (the one moment the bearer token is visible), revoke. Non-admins get the
// 401 as a hint instead of the list.
async function apiTokensSection() {
  const box = el("div", {});
  let tokens = [];
  try {
    tokens = (await api.get("/api/tokens")).tokens || [];
  } catch (err) {
    return el("p", { class: "inline-note" }, "Only admins can manage API tokens.");
  }
  const status = el("p", { class: "inline-note", role: "status" });
  const revealBox = el("div", {});
  for (const t of tokens) {
    box.append(el("div", { class: "list-row" },
      el("span", { class: "grow" },
        el("strong", {}, t.name),
        el("span", { class: "muted" }, t.active ? `  created ${relTime(t.created_at)}` : "  revoked")),
      t.active ? el("button", {
        class: "ghost danger", onclick: async () => {
          await api.del(`/api/tokens/${t.id}`);
          await refreshBoot();
          showSettingsModal();
        },
      }, "Revoke") : null));
  }
  const nameInput = el("input", { type: "text", placeholder: "What's this token for? (e.g. reporting)" });
  nameInput.style.flex = "1";
  box.append(el("div", { class: "form-row" }, nameInput,
    el("button", {
      class: "action", onclick: async () => {
        const name = nameInput.value.trim();
        if (!name) return;
        try {
          const made = await api.post("/api/tokens", { name });
          nameInput.value = "";
          // Pair the server's half (token) with this browser's half (key).
          revealBox.replaceChildren(
            el("p", { class: "inline-note" },
              `Credential for “${made.name}” — copy it now, it won't be shown again:`),
            el("div", { class: "share-box" }, `JELLY_TOKEN=${made.token}`),
            el("div", { class: "share-box" }, `JELLY_TEAM_KEY=${session.priv}`));
          await refreshBoot();
        } catch (err) { status.textContent = "Failed: " + err.message; }
      },
    }, "Create token")), revealBox, status);
  return box;
}

async function showSupportShareModal(subject) {
  const convID = state.openId;
  const { shares } = await api.get(`/api/conversations/${convID}/shares`);
  const note = el("input", { type: "text", placeholder: "Optional note for support (what should they look at?)" });
  note.style.flex = "1";
  const expirySel = el("select", { "aria-label": "Grant expires" },
    el("option", { value: String(24 * 3600_000) }, "expires in 24 hours"),
    el("option", { value: String(7 * 24 * 3600_000) }, "expires in 7 days"));
  const status = el("p", { class: "inline-note", role: "status" });
  const shareBtn = el("button", { class: "primary" }, "Share this conversation");

  shareBtn.addEventListener("click", async () => {
    shareBtn.disabled = true;
    status.textContent = "Sealing to the support key…";
    try {
      // Build the bundle CLIENT-SIDE from already-decrypted messages, then
      // seal it to the vendor's support public key. The server stores a blob
      // it cannot read; the expiry inside the seal is the authoritative one.
      const exp = Date.now() + Number(expirySel.value);
      const messages = [];
      for (const m of state.detail.messages) {
        const body = await unseal(m.sealed);
        if (!body) continue;
        messages.push({
          inbound: m.inbound,
          who: m.inbound
            ? (body.from?.name || body.from?.email || "sender")
            : (m.autoresponse ? "Autoresponder" : memberName(m.member_id)),
          at: m.sent_at,
          text: body.text || "",
          html: body.text ? "" : (body.html || ""),
        });
      }
      const bundle = {
        v: 1,
        team: state.boot.team.name,
        conversation_id: convID,
        shared_by: { name: state.boot.me.name, email: state.boot.me.email },
        exp,
        subject,
        note: note.value.trim() || undefined,
        messages,
      };
      const sealed = await sealForPub(state.boot.team.support_pub, bundle);
      await api.post(`/api/conversations/${convID}/share-support`, { sealed, expires_at: exp });
      await openConversation(convID, { silent: true });
      showSupportShareModal(subject); // repaint with the new grant listed
    } catch (err) {
      status.textContent = "Failed: " + err.message;
      shareBtn.disabled = false;
    }
  });

  modal("Share with support",
    el("p", { class: "inline-note" },
      "This re-seals the conversation's messages and subject to the support team's key and records the grant in the activity trail. ",
      el("strong", {}, "Internal notes and drafts are never included."),
      " Support can open exactly this conversation, until the grant expires or you revoke it."),
    ...(shares || []).map((sh) =>
      el("div", { class: "list-row" },
        el("span", { class: "grow" },
          `Granted by ${memberName(sh.member_id)} · ${fullTime(sh.created_at)}`,
          el("span", { class: "muted" }, sh.expired ? " · expired" : ` · expires ${fullTime(sh.expires_at)}`)),
        el("button", { class: "ghost danger", onclick: async () => {
          await api.del(`/api/support/shares/${sh.id}`);
          await openConversation(convID, { silent: true });
          showSupportShareModal(subject);
        } }, "Revoke"),
      )),
    el("h3", {}, "New grant"),
    el("div", { class: "form-row" }, note),
    el("div", { class: "form-row" }, expirySel, shareBtn),
    status);
}

function showMailboxesModal() {
  const mailboxes = state.boot.mailboxes || [];
  const members = (state.boot.members || []).filter((m) => m.active && m.kind !== "api");
  const name = el("input", { type: "text", placeholder: "New mailbox name", "aria-label": "New mailbox name" });
  const status = el("p", { class: "inline-note", role: "status" });
  modal("Mailboxes",
    el("p", { class: "inline-note" },
      "Conversations always live in at least one mailbox; rules can move them. Members see only the mailboxes they belong to — admins and owners see everything."),
    ...mailboxes.map((mb) => {
      const rename = el("input", { type: "text", value: mb.name, "aria-label": `Rename ${mb.name}` });
      rename.addEventListener("change", async () => {
        await api.post(`/api/mailboxes/${mb.id}`, { name: rename.value });
        await refreshBoot();
      });
      return el("div", { class: "list-row" },
        el("span", { class: "grow" },
          rename,
          el("div", { class: "muted" },
            `${countLabel(mb.member_ids.length, "member")}`,
            mb.default ? " · default" : ""),
          el("div", { class: "cond-row" },
            ...members.map((m) => {
              const cb = el("input", { type: "checkbox" });
              cb.checked = mb.member_ids.includes(m.id);
              cb.addEventListener("change", async () => {
                await api.post(`/api/mailboxes/${mb.id}/members`, { member_id: m.id, on: cb.checked });
                await refreshBoot();
              });
              return el("label", {}, cb, " " + m.name);
            }))),
        mb.default ? null : el("button", {
          class: "action", onclick: async () => {
            await api.post(`/api/mailboxes/${mb.id}`, { default: true });
            await refreshBoot();
            showMailboxesModal();
          },
        }, "Make default"),
      );
    }),
    el("h3", {}, "New mailbox"),
    el("div", { class: "form-row" }, name,
      el("button", {
        class: "primary", onclick: async () => {
          if (!name.value.trim()) return;
          try {
            await api.post("/api/mailboxes", { name: name.value.trim() });
            await refreshBoot();
            showMailboxesModal();
          } catch (err) { status.textContent = err.message; }
        },
      }, "Create")),
    status);
}

async function showProfileModal() {
  const me = state.boot.me;
  const name = el("input", { type: "text", value: me.name, "aria-label": "Your name" });
  const signature = el("textarea", { rows: "3", placeholder: "Your signature (appended to replies; stored sealed)" });
  signature.style.width = "100%";
  signature.value = (await unseal(me.signature_sealed))?.html?.replace(/<br\s*\/?>/g, "\n").replace(/<[^>]+>/g, "") || "";
  const file = el("input", { type: "file", accept: "image/*", "aria-label": "Avatar image" });
  const status = el("p", { class: "inline-note", role: "status" });
  const preview = avatarEl("m", me.id, me.name, me.email);
  modal("Your profile",
    el("div", { class: "list-row" }, preview,
      el("span", { class: "grow" }, el("strong", {}, me.name), el("div", { class: "muted" }, me.email + " · " + me.role)),
    ),
    el("div", { class: "form-row" }, el("span", { class: "muted" }, "Name"), name),
    el("h3", {}, "Signature"),
    signature,
    el("h3", {}, "Avatar"),
    el("p", { class: "inline-note" },
      "Uploads are sealed to the team key like everything else. Without one we check gravatar for your address (the server caches the check), then fall back to initials."),
    el("div", { class: "form-row" }, file),
    el("div", { class: "form-row" },
      el("button", {
        class: "primary", onclick: async () => {
          try {
            const sigText = signature.value.trim();
            const sigSealed = sigText
              ? await sealForPub(state.boot.team.pub, { html: sigText.replace(/\n/g, "<br>") })
              : "";
            await api.post("/api/profile", { name: name.value.trim(), signature_sealed: sigSealed });
            if (file.files[0]) {
              const bytes = await downscaleImage(file.files[0], 128);
              const sealed = await sealBytesForPub(state.boot.team.pub, bytes);
              await fetch("/api/profile/avatar", {
                method: "POST",
                headers: { Authorization: "Bearer " + session.token },
                body: sealed,
              });
              avatarCache.delete(`m:${me.id}`);
            }
            await refreshBoot();
            status.textContent = "Saved.";
          } catch (err) { status.textContent = "Failed: " + err.message; }
        },
      }, "Save profile")),
    el("h3", {}, "Password sign-in"),
    el("p", { class: "inline-note" },
      "Sets an email + password sign-in for /signin. The password wraps your credentials in this browser — the server stores only the wrapped blob and can't read it."),
    (() => {
      const pw = el("input", { type: "password", placeholder: "New password (12+ characters)", autocomplete: "new-password", "aria-label": "New password" });
      const pw2 = el("input", { type: "password", placeholder: "Repeat it", autocomplete: "new-password", "aria-label": "Repeat password" });
      return el("div", { class: "form-row" }, pw, pw2,
        el("button", {
          class: "action", onclick: async () => {
            if (pw.value.length < 12) { status.textContent = "Use at least 12 characters."; return; }
            if (pw.value !== pw2.value) { status.textContent = "Passwords don't match."; return; }
            try {
              const wrapped = await wrapWithPassword(pw.value, { token: session.token, priv: session.priv });
              await api.post("/api/profile/password", { wrapped });
              pw.value = pw2.value = "";
              status.textContent = "Password set — you can sign in with email + password now.";
            } catch (err) { status.textContent = "Failed: " + err.message; }
          },
        }, "Set password"),
        el("button", {
          class: "ghost", onclick: async () => {
            try {
              await api.post("/api/profile/password", { wrapped: "" });
              status.textContent = "Password sign-in turned off.";
            } catch (err) { status.textContent = "Failed: " + err.message; }
          },
        }, "Turn off"));
    })(),
    status);
}

// downscaleImage: canvas-resize to a square thumbnail, JPEG bytes out. Also
// strips EXIF by re-encoding (the Eleven convention for uploads).
async function downscaleImage(fileObj, size) {
  const bitmap = await createImageBitmap(fileObj);
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = size;
  const ctx = canvas.getContext("2d");
  const side = Math.min(bitmap.width, bitmap.height);
  ctx.drawImage(bitmap, (bitmap.width - side) / 2, (bitmap.height - side) / 2, side, side, 0, 0, size, size);
  const blob = await new Promise((resolve) => canvas.toBlob(resolve, "image/jpeg", 0.85));
  return new Uint8Array(await blob.arrayBuffer());
}

async function showMembersModal() {
  const me = state.boot.me;
  const isAdmin = me.role === "admin" || me.role === "owner";
  const email = el("input", { type: "email", placeholder: "teammate@example.com", "aria-label": "Invite email" });
  const roleSel = el("select", { "aria-label": "Invite role" },
    el("option", { value: "member" }, "member"),
    el("option", { value: "admin" }, "admin"));
  const linkBox = el("div", {});
  const status = el("p", { class: "inline-note", role: "status" });

  modal("Members",
    ...state.boot.members.filter((m) => m.kind !== "api").map((m) =>
      el("div", { class: "list-row" },
        avatarEl("m", m.id, m.name, m.email),
        el("span", { class: "grow" },
          el("strong", {}, m.name), el("span", { class: "muted" }, ` ${m.email}`),
          m.active ? null : el("span", { class: "muted" }, " · deactivated")),
        (isAdmin && m.id !== me.id)
          ? (() => {
              const roleSelect = el("select", { "aria-label": `Role for ${m.name}` },
                ...["member", "admin", "owner"].map((r) =>
                  el("option", { value: r, ...(m.role === r ? { selected: "" } : {}) }, r)));
              roleSelect.addEventListener("change", async () => {
                await api.post(`/api/members/${m.id}`, { role: roleSelect.value });
                await refreshBoot();
              });
              return roleSelect;
            })()
          : el("span", { class: "muted" }, m.role),
        (isAdmin && m.id !== me.id) ? el("button", {
          class: "ghost danger", onclick: async () => {
            await api.post(`/api/members/${m.id}`, { active: !m.active });
            await refreshBoot();
            showMembersModal();
          },
        }, m.active ? "Deactivate" : "Reactivate") : null,
      )),
    isAdmin ? el("h3", {}, "Invite a teammate") : null,
    isAdmin ? el("div", { class: "form-row" }, email, roleSel,
      el("button", {
        class: "primary", onclick: async () => {
          try {
            const inv = await api.post("/api/invites", { email: email.value.trim(), role: roleSel.value });
            // Invite link: the token in the path (the server stores only its
            // hash), the TEAM PRIVATE KEY in the #fragment — never sent.
            const url = `${location.origin}${inv.path}#${session.priv}`;
            linkBox.replaceChildren(
              el("p", { class: "inline-note" },
                "Share this link privately — its #fragment carries the team key:"),
              el("div", { class: "share-box" }, url));
          } catch (err) { status.textContent = err.message; }
        },
      }, "Create invite")) : null,
    linkBox, status);
}

async function refreshBoot() {
  state.boot = await api.get("/api/boot");
  renderSidebar();
}

// ---- the Jelly look ---------------------------------------------------------------
// Two skins over one DOM: the classic three-pane mail client, and the Rails
// app's full-page centered look (top bar, view switcher on the list title,
// one thing on screen at a time). The switch is a body class + localStorage
// preference; style.css carries the differences, these are the behavioural
// extras.

function jellyLook() {
  return (localStorage.getItem("jelly_look") || "jelly") === "jelly";
}

function setLook(look) {
  localStorage.setItem("jelly_look", look);
  applyLook();
  renderSidebar();
}

function applyLook() {
  document.body.classList.toggle("jelly-look", jellyLook());
}

function showViewMenu() {
  const menu = el("div", { class: "view-menu", role: "menu" });
  const item = (label, active, go, extra) =>
    el("button", {
      class: "view-menu-item" + (active ? " active" : ""), role: "menuitem",
      onclick: () => { menu.remove(); go(); },
    }, extra, label);
  menu.append(
    ...VIEWS.map(([kind, label]) =>
      item(label, state.view.kind === kind && !state.view.label && !state.view.mailbox, () => setView({ kind }))),
    (state.boot.mailboxes || []).length ? el("div", { class: "view-menu-title" }, "Mailboxes") : null,
    ...(state.boot.mailboxes || []).map((mb) =>
      item(mb.name, state.view.mailbox === mb.id, () => setView({ kind: "inbox", mailbox: mb.id }))),
    (state.boot.labels || []).length ? el("div", { class: "view-menu-title" }, "Labels") : null,
    ...(state.boot.labels || []).map((l) =>
      item(l.name, state.view.label === l.id, () => setView({ kind: "all", label: l.id }),
        el("span", { class: `chip label-${l.color}`, "aria-hidden": "true" }, "●"))),
  );
  $("list-head").append(menu);
  const dismiss = (e) => {
    if (!menu.contains(e.target)) { menu.remove(); document.removeEventListener("click", dismiss, true); }
  };
  setTimeout(() => document.addEventListener("click", dismiss, true), 0);
  menu.querySelector("button")?.focus();
}

$("brand").addEventListener("click", () => setView({ kind: "inbox" }));
$("topbar-compose").addEventListener("click", () => showComposeModal());
$("topbar-help").addEventListener("click", () => showShortcutHelp());
$("topbar-classic").addEventListener("click", () => setLook("classic"));
$("list-title").addEventListener("click", () => {
  if (document.body.classList.contains("jelly-look")) showViewMenu();
});
// The top-bar search proxies the (hidden) list-pane search so one code path
// owns querying, highlighting, and the sealed index.
$("topbar-search").addEventListener("input", () => {
  $("search-input").value = $("topbar-search").value;
  $("search-input").dispatchEvent(new Event("input"));
});
$("topbar-search").addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    e.stopPropagation();
    $("topbar-search").value = "";
    $("search-input").value = "";
    clearSearch();
  }
});
applyLook();

// ---- keyboard shortcuts ---------------------------------------------------------
// Jelly's set, verbatim where the feature exists here: j/k move the list
// cursor, o/Enter opens, u/Esc goes back, e archives, ! spams, r replies,
// c comments (or composes from the list), z undoes a pending send, / searches,
// g+letter jumps to a view, gg jumps to the top, ? shows the sheet.

const GOTO_VIEWS = { i: "inbox", a: "all", s: "sent", z: "snoozed", d: "archived", t: "trash", "!": "spam", v: "activity" };
let gotoArmedAt = 0; // g pressed, waiting ≤1.5s for its second key

function listRows() {
  return [...$("list").querySelectorAll(".row[data-id]")];
}

function cursorId() {
  const r = $("list").querySelector(".row.cursor");
  return r ? Number(r.dataset.id) : null;
}

function setCursor(rows, idx) {
  rows.forEach((r) => r.classList.remove("cursor"));
  if (rows[idx]) {
    rows[idx].classList.add("cursor");
    rows[idx].scrollIntoView({ block: "nearest" });
  }
}

function moveCursor(delta) {
  const rows = listRows();
  if (!rows.length) return;
  const at = rows.findIndex((r) => r.classList.contains("cursor"));
  setCursor(rows, at === -1 ? (delta > 0 ? 0 : rows.length - 1)
    : Math.min(rows.length - 1, Math.max(0, at + delta)));
}

function closeDetail() {
  state.openId = null;
  state.composer = null;
  document.body.classList.remove("conv-open");
  syncURL(viewPath());
  $("detail").hidden = true;
  $("detail-empty").hidden = false;
  loadList().catch(die);
}

// Archive/spam apply to the open conversation, else the cursor row.
async function actOnFocused(body) {
  const id = state.openId || cursorId();
  if (!id) return;
  if (id === state.openId) return act("status", body);
  await api.post(`/api/conversations/${id}/status`, body);
  await loadList();
}

function showShortcutHelp() {
  const row = (what, ...keys) => el("div", { class: "list-row" },
    el("span", { class: "grow" }, what),
    ...keys.map((k) => el("kbd", {}, k)));
  modal("Keyboard shortcuts",
    row("Move through the list", "J", "K"),
    row("Open the selected conversation", "O", "↵"),
    row("Back to the list", "U", "Esc"),
    row("Archive", "E"),
    row("Report spam", "!"),
    row("Reply", "R"),
    row("Comment — compose from the list", "C"),
    row("Undo a send in its window", "Z"),
    row("Search", "/"),
    row("Go to Inbox / All / Sent / snoo(Z)ed / Done / Trash / spam(!)", "G", "then", "I·A·S·Z·D·T·!"),
    row("Top of the list", "G", "G"),
    row("This sheet", "?"));
}

function isTyping(e) {
  const t = e.target;
  return t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.tagName === "SELECT" || t.isContentEditable);
}

document.addEventListener("keydown", (e) => {
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === "Escape") {
    if ($("modal-root").hasChildNodes()) $("modal-root").replaceChildren();
    else if (state.openId) closeDetail();
    return;
  }
  if (isTyping(e) || $("modal-root").hasChildNodes()) return;

  if (gotoArmedAt && Date.now() - gotoArmedAt < 1500) {
    gotoArmedAt = 0;
    if (e.key === "g") { setCursor(listRows(), 0); $("list").scrollTop = 0; return; }
    const kind = GOTO_VIEWS[e.key];
    if (kind) setView({ kind });
    return;
  }
  if (e.key === "g") { gotoArmedAt = Date.now(); return; }

  switch (e.key) {
    case "j": moveCursor(1); break;
    case "k": moveCursor(-1); break;
    case "o": case "Enter": {
      const id = cursorId();
      if (id) openConversation(id).catch(die);
      break;
    }
    case "u": if (state.openId) closeDetail(); break;
    case "e": actOnFocused({ status: "archived" }).catch(die); break;
    case "!": actOnFocused({ status: "spam" }).catch(die); break;
    case "r": if (state.openId && state.composer) { e.preventDefault(); state.composer.expandReply(); } break;
    case "c":
      e.preventDefault();
      if (state.openId && state.composer) state.composer.expandComment();
      else showComposeModal();
      break;
    case "z": undoSend(); break;
    case "/":
      e.preventDefault();
      (document.body.classList.contains("jelly-look") ? $("topbar-search") : $("search-input")).focus();
      break;
    case "?": showShortcutHelp(); break;
  }
});

$("me-menu-btn").addEventListener("click", showMembersModal);

boot();
