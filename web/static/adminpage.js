// 🤖 adminpage.js: Admin as a page of its own. Its topics sit down the side,
// and on a phone they're a list that opens one at a time. It's fetched the
// first time an admin opens it (adminway.js).
//
// Overview, People, Invites and links, and Reports are pages of their own
// (adminoverview.js, adminpeoplepage.js, adminlinkspage.js,
// adminreportspage.js), drawn from one reading of who's here and what's waiting.
// So are Name and photo, Server, and Apps and bots (adminprofilepage.js,
// adminserverpage.js, adminappspage.js, adminbotspage.js), drawn from the
// space's settings, and Access levels (adminlevelspage.js). Each is made once
// and shown when it's asked for, so half-written text is still there after a
// look at another topic. Admin's own chat still shows adminpanel.js, and only
// its styles are used here.
import { styles as panelStyles } from "/static/adminpanel.js";
import { installedApps } from "/static/adminappsbridge.js";
import { appsPage, installedPages, styles as appStyles } from "/static/adminappspage.js";
import { BOTS, NEW_BOT, APPS, PASTED, aboutApps, appIn, botAt, botIn } from "/static/adminappswords.js";
import { botPage, botsPage, newBotPage } from "/static/adminbotspage.js";
import { needs, paintOverview } from "/static/adminoverview.js";
import { peopleList, personPage, styles as peopleStyles } from "/static/adminpeoplepage.js";
import { ASKING, NEW, askingPage, invitesPage, linkPage, linkStore, newLinkPage, styles as linkStyles } from "/static/adminlinkspage.js";
import { FORM, pageStore, profilePage, styles as profileStyles } from "/static/adminprofilepage.js";
import { repairPage, serverPage } from "/static/adminserverpage.js";
import { logPage, reportPage, reportsList, styles as reportStyles } from "/static/adminreportspage.js";
import { contributePage, donationsPage, levelPage, levelsPage, membersPage, newLevelPage, pricePage, readLevels, styles as levelStyles } from "/static/adminlevelspage.js";
import { CONTRIBUTE_AT, DONATIONS_AT, NEW_AT, readAt } from "/static/adminlevelwords.js";
import { chevron, orSay, repaint, styles as rowStyles } from "/static/adminrows.js";
import { backToChats, openAdmin, topicRead } from "/static/adminway.js";
import { LOAD, LOG, TOPICS } from "/static/admintopics.js";
import { askingCount, reportCount } from "/static/adminwords.js";
import { setupBridge } from "/static/apps.js";
import { injectStyles } from "/static/appmount.js";
import { h } from "/static/dom.js";
import { showNewChat } from "/static/lazysurfaces.js";
import { qrCanvas } from "/static/qrcode.js";

const NARROW = "(max-width: 720px)"; // where the chats go to one column too

const styles = `
.adminpage-side { width: 256px; flex: none; overflow-y: auto; background: var(--panel); border-right: 1px solid var(--border); padding: 12px 10px calc(16px + env(safe-area-inset-bottom, 0px)) calc(10px + env(safe-area-inset-left, 0px)); }
.adminpage h1 { margin: 0; font-size: 26px; line-height: 1.2; letter-spacing: -0.01em; overflow-wrap: anywhere; }
.adminpage-side h1 { font-size: 20px; margin: 12px 10px 12px; }
.adminpage-side a { display: flex; align-items: center; gap: 8px; min-height: 42px; padding: 8px 12px; border-radius: 10px; color: var(--ink); text-decoration: none; font-size: 15px; line-height: 1.25; }
.adminpage-side a > span:first-child { flex: 1; }
.adminpage-side .adminpage-count { color: var(--muted); font-variant-numeric: tabular-nums; }
.adminpage-side .adminpage-badge { min-width: 22px; box-sizing: border-box; padding: 1px 7px; border-radius: 99px; background: var(--accent); color: var(--accent-ink); font-size: 13px; font-weight: 600; text-align: center; font-variant-numeric: tabular-nums; }
.adminpage-heard { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; }
.adminpage-needs, .adminpage-side .adminhead, .adminpage-side .adminpage-count { display: none; }
.adminpage-head { display: flex; flex-wrap: wrap; align-items: center; gap: 12px 16px; margin-bottom: 20px; }
.adminpage-head h1 { flex: 1; min-width: min(100%, 120px); }
.adminpage-failed p { margin: 0 0 14px; font-size: 15px; line-height: 1.45; }
.adminpage-side a svg { display: none; }
.adminpage-side a:hover { background: color-mix(in srgb, var(--ink) 6%, transparent); }
.adminpage-side a[aria-current] { background: color-mix(in srgb, var(--accent) 18%, transparent); box-shadow: inset 3px 0 0 var(--accent); font-weight: 600; }
.adminpage-main { flex: 1; min-width: 0; overflow-y: auto; }
.adminpage-in { max-width: 740px; padding: 32px calc(40px + env(safe-area-inset-right, 0px)) calc(56px + env(safe-area-inset-bottom, 0px)) 40px; }
.adminpage-up { display: none; align-items: center; gap: 4px; min-height: 44px; padding: 6px 12px 6px 0; color: var(--ink); text-decoration: none; }
.adminpage-up.always { display: inline-flex; margin: -14px 0 4px -6px; }
.adminpage-up svg { width: 20px; height: 20px; }
.adminpage .admin-preview { box-shadow: none; border-color: var(--border); border-radius: 14px; }
.adminpage .admin-preview-caption { margin-bottom: 20px; }
@media (max-width: 720px) {
  .adminpage-side { width: 100%; border: 0; background: none; padding-top: calc(8px + env(safe-area-inset-top, 0px)); padding-right: calc(10px + env(safe-area-inset-right, 0px)); }
  .adminpage-side h1 { font-size: 30px; margin: 6px 10px 14px; }
  .adminpage-needs, .adminpage-side .adminhead, .adminpage-side .adminpage-count { display: block; }
  .adminpage-needs { margin: 0 0 4px; }
  .adminpage-side li[data-topic=""] { display: none; } /* this is Overview */
  .adminpage-side ul:not(.adminrows):has(> li[data-topic=""]) { border: 0; }
  .adminpage .adminpage-side .adminhead { margin: 24px 6px 8px; }
  .adminpage .adminpage-needs .adminhead:first-child { margin-top: 0; }
  .adminpage-side ul { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; overflow: hidden; }
  .adminpage-side li + li { border-top: 1px solid var(--border); }
  .adminpage-side a { min-height: 52px; padding: 10px 16px; font-size: 17px; border-radius: 0; }
  .adminpage-side a:focus-visible { outline-offset: -3px; }
  .adminpage-side a svg { display: block; width: 18px; height: 18px; color: var(--muted); transform: rotate(180deg); }
  .adminpage-in { padding: calc(8px + env(safe-area-inset-top, 0px)) 16px calc(40px + env(safe-area-inset-bottom, 0px)); }
  .adminpage-main h1 { font-size: 30px; margin: 6px 4px 0; }
  .adminpage-up, .adminpage-up.always { display: inline-flex; margin: 0; font-size: 17px; }
  .adminpage-up svg { width: 22px; height: 22px; }
  .adminpage[data-topic=""] .adminpage-main, .adminpage:not([data-topic=""]) .adminpage-side { display: none; }
}
`;

export function mount(page) {
  injectStyles("admin-ui", panelStyles);
  injectStyles("adminpage", rowStyles + peopleStyles + reportStyles + linkStyles + profileStyles + appStyles + levelStyles + styles);
  const bridge = setupBridge();

  // On a phone this is Admin's front page: what needs you, then the topics.
  const badge = {};
  const count = {};
  const link = (t) => h("a", { href: "#admin" + (t.id && "/" + t.id), "data-topic": t.id }, h("span", null, t.title),
    count[t.id] = h("span", { class: "adminpage-count" }), badge[t.id] = h("span", { class: "adminpage-badge", hidden: true }), chevron());
  const links = TOPICS.map(link);
  const list = (some) => h("ul", { style: "list-style:none;margin:0;padding:0" }, some.map((a) => h("li", { "data-topic": a.dataset.topic }, a)));
  const listTitle = h("h1", { tabindex: "-1" }, "Admin");
  const needsBox = h("div", { class: "adminpage-needs" });
  const isPeople = (a) => a.dataset.topic === "people" || a.dataset.topic === "invites" || a.dataset.topic === "reports";
  const side = h("nav", { class: "adminpage-side", "aria-label": "Admin" }, backToChats(), listTitle, needsBox,
    list(links.slice(0, 1)), h("h2", { class: "adminhead" }, "People"), list(links.filter(isPeople)),
    h("h2", { class: "adminhead" }, "This space"), list(links.slice(1).filter((a) => !isPeople(a))));

  const title = h("h1", { tabindex: "-1" });
  const upTo = h("span");
  const up = h("a", { class: "adminpage-up" }, chevron(), upTo);
  const overview = h("div");
  const everyone = peopleList({ bridge });
  const someone = personPage({ bridge, qrCanvas, reload: () => load(), leave: () => openAdmin("people", true) });
  const reports = reportsList({ bridge });
  const report = reportPage({ bridge, reload: () => load(), redraw: () => draw() });
  const log = logPage({ bridge });
  const store = linkStore({ bridge, changed: () => { if (page.isConnected) { paintLinks(); paint(); } } });
  const toLink = (id) => openAdmin("invites" + (id && "/" + id), true);
  const invites = invitesPage({ bridge, store, qrCanvas });
  const asking = askingPage({ bridge, store, reload: () => load(), redraw: () => draw() });
  const joinLink = linkPage({ bridge, store, open: toLink });
  const newLink = newLinkPage({ bridge, store, open: toLink });
  const invite = h("button", { type: "button", class: "adminpage-act", onclick: () => showNewChat("invite") }, "Invite someone");
  const save = h("button", { type: "submit", form: FORM, class: "adminpage-act" }, "Save");
  const space = pageStore({ read: bridge.groupInfo, changed: () => { if (page.isConnected) { paintSpace(); paint(); } } });
  const profile = profilePage({ bridge, store: space });
  const server = serverPage({ bridge, store: space });
  const repair = repairPage({ bridge });
  const toApps = (at) => openAdmin("apps/" + at, true);
  const files = pageStore({ read: installedApps, changed: () => { if (page.isConnected) { paintFiles(); paint(); } } });
  const { list: installed, paste, one: app } = installedPages({ store: files, open: toApps });
  const apps = appsPage({ bridge, store: space, installed: files });
  const bots = botsPage({ store: space });
  const bot = botPage({ bridge, reload: () => load() });
  const newBot = newBotPage({ store: space, reload: () => load(), added: (r, here) => { if (here) { bot.added(r); toApps(botAt(r.id)); } } });
  const tiers = pageStore({ read: readLevels(bridge), changed: () => { if (page.isConnected) { paintLevels(); paint(); } } });
  const onTier = { bridge, store: tiers, changed: () => Promise.all([tiers.read(), load()]) };
  const levels = levelsPage(onTier);
  const level = levelPage(onTier);
  const members = membersPage(onTier);
  const price = pricePage(onTier);
  const newLevel = newLevelPage({ ...onTier, open: (at) => openAdmin("levels/" + at, true) });
  const donations = donationsPage({ bridge });
  const contribute = contributePage({ bridge });
  // In place of a page when what it shows couldn't be read.
  const retry = h("button", { type: "button", onclick: async () => {
    retry.disabled = true;
    let late = false;
    await orSay(Promise.all([load(), its(place)?.read()]), () => { late = true; retry.disabled = false; });
    retry.disabled = false;
    if (failed.hidden && !late) title.focus({ preventScroll: true });
  } }, "Try again");
  const failed = h("div", { class: "adminpage-failed", hidden: true }, h("p", { role: "status" }, LOAD), retry);
  const main = h("main", { class: "adminpage-main" }, h("div", { class: "adminpage-in" },
    up, h("div", { class: "adminpage-head" }, title, invite, save), failed, overview, everyone.box, someone.box, reports.box, report.box, log.box, invites.box, asking.box, joinLink.box, newLink.box, profile.box, server.box, repair.box, apps.box, bots.box, bot.box, newBot.box, installed.box, paste.box, app.box,
    levels.box, level.box, members.box, price.box, newLevel.box, donations.box, contribute.box));
  page.append(side, main);

  const narrow = matchMedia(NARROW);
  let place = null; // { topic, id }: whose page, or which link or report
  let data = null;
  let missed = false; // the last read failed
  let turn = 0;
  // its: what a topic is drawn from, when that isn't data.
  const its = ({ topic, id }) => (topic === "invites" ? store : topic === "levels" ? tiers : topic === "apps" && aboutApps(id) ? files : topic === "profile" || topic === "server" || topic === "apps" ? space : null);

  // load reads what Overview, People and the counts are made of. A refresh that
  // fails leaves what's there.
  async function load() {
    const mine = ++turn;
    const [all, filed, knocks, levels] = await orSay(Promise.all([bridge.people(), bridge.reports(), bridge.joinRequests(), bridge.levels().catch(() => null)]), () => {
      if (data || !page.isConnected) return; // whichever read it is: a busy space keeps starting new ones
      missed = true;
      paint();
    });
    const got = !!(all && filed && knocks);
    // An older read never replaces a newer one, but it's better than nothing.
    if ((mine !== turn && (data || !got)) || !page.isConnected) return;
    missed = !got;
    if (!missed) {
      data = {
        all, asking: knocks,
        reports: filed,
        here: all.filter((p) => p.joined && !p.is_agent),
        // An invite whose link has run out can still be cancelled or sent again.
        waiting: all.filter((p) => !p.joined && !p.is_agent),
        levels: levels || [],
        levelsOf: (id) => (levels || []).filter((l) => l.members.includes(id)).map((l) => l.name),
      };
    }
    draw();
    log.refresh();
  }

  function draw() {
    if (data) {
      data.open = data.reports.filter((r) => r.status === "open");
      paintCounts();
      paintOverview(overview, data, { bridge });
      everyone.paint(data);
      someone.paint(data);
      reports.paint(data);
      report.paint(data);
      for (const p of [apps, bots, bot, level, members]) p.paint(data);
      paintLinks();
    }
    paint();
  }

  const paintCounts = () => {
    repaint(needsBox, needs(data));
    // The number is for looking at; read aloud, it says what it counts.
    const pill = (el, n, says) => {
      el.hidden = !n;
      el.replaceChildren(h("span", { "aria-hidden": "true" }, n.toLocaleString()), h("span", { class: "adminpage-heard" }, says(n)));
    };
    pill(badge.reports, data.open.length, reportCount);
    pill(badge.invites, data.asking.length, askingCount);
    count.people.textContent = data.here.length.toLocaleString();
    count.levels.textContent = data.levels.length ? data.levels.length.toLocaleString() : "";
  };

  const paintLinks = () => {
    if (!data || !store.got) return;
    for (const p of [invites, asking, joinLink, newLink]) p.paint(data);
  };

  const paintSpace = () => {
    if (space.got) for (const p of [profile, server, apps, bots, newBot]) p.paint();
  };

  const paintFiles = () => {
    if (files.got) for (const p of [installed, app, apps]) p.paint();
  };

  const paintLevels = () => {
    if (tiers.got) for (const p of [levels, level, members, price]) p.paint();
  };

  // part is the page within a topic, if one's open. onScreen is what's been
  // looked at: one report or link isn't the list of what's waiting.
  const parts = { people: () => someone, reports: (id) => (id === LOG ? log : report), invites: (id) => (id === ASKING ? asking : id === NEW ? newLink : joinLink), server: () => repair,
    apps: (id) => ({ [BOTS]: bots, [NEW_BOT]: newBot, [APPS]: installed, [PASTED]: paste }[id] || (appIn(id) ? app : bot)),
    levels: (id) => ({ [NEW_AT]: newLevel, [DONATIONS_AT]: donations, [CONTRIBUTE_AT]: contribute }[id] || { members, price }[readAt(id)?.page] || level) };
  const part = () => (place.id ? parts[place.topic](place.id) : null);
  const onScreen = () => (place && (!place.id || place.topic === "people" || place.id === ASKING) ? place.topic : "");

  const paint = () => {
    if (!place) return;
    const { topic } = place, one = part();
    if (one && one.gone()) return openAdmin(one.up ? one.up.href.slice(7) : topic, true); // removed, or never here
    const at = TOPICS.find((t) => t.id === topic);
    const list = narrow.matches && !topic;
    const from = its(place);
    const alone = from === files || (from === space && topic !== "apps"); // these need nothing from data
    const ready = one === repair || ((alone || !!data) && (!from || !!from.got));
    page.dataset.topic = topic;
    title.textContent = (one && one.name()) || at.title;
    up.href = one && one.up ? one.up.href : one ? "#admin/" + topic : "#admin";
    upTo.textContent = one && one.up ? one.up.title : one ? at.title : "Admin";
    up.classList.toggle("always", !!one);
    invite.hidden = !(topic === "people" || topic === "invites") || !!one || !ready;
    save.hidden = topic !== "profile" || !ready;
    failed.hidden = one === log || ready || !((missed && !alone) || (from && from.failed));
    overview.hidden = topic !== "" || !ready;
    for (const [on, p] of [["people", everyone], ["reports", reports], ["invites", invites], ["profile", profile], ["server", server], ["apps", apps], ["levels", levels]]) p.box.hidden = topic !== on || !!one || !ready;
    for (const p of [someone, report, asking, joinLink, newLink, repair, bots, bot, newBot, installed, paste, app, level, members, price, newLevel, donations, contribute]) p.box.hidden = one !== p || !ready;
    log.box.hidden = one !== log;
    for (const a of links) {
      if (a.dataset.topic === topic && !list) a.setAttribute("aria-current", "page");
      else a.removeAttribute("aria-current");
    }
    if (data) topicRead(onScreen());
  };
  narrow.addEventListener("change", () => page.isConnected && paint());
  load();

  return {
    show: (to) => {
      if (place && to.topic === place.topic && to.id === place.id) return;
      const from = its(to);
      const into = !!from && !(place && its(place) === from);
      place = to;
      const one = part(); // nobody’s, and no report, on any other page
      someone.show(one === someone ? to.id : "");
      report.show(one === report ? to.id : "");
      log.show(one === log);
      joinLink.show(one === joinLink ? to.id : "");
      asking.show();
      newLink.show();
      profile.show();
      server.show();
      repair.show(to.topic === "server" ? to.id : "");
      apps.show(to.topic === "apps" && !one);
      bots.show(one === bots);
      bot.show(one === bot ? botIn(to.id) || "none" : "");
      newBot.show(one === newBot);
      installed.show();
      paste.show();
      app.show(one === app ? appIn(to.id) : "");
      const tier = readAt(to.id)?.id || "none";
      levels.show(to.topic === "levels" && !one);
      for (const p of [level, members, price]) p.show(one === p ? tier : "");
      newLevel.show();
      donations.show(one === donations);
      contribute.show(one === contribute);
      if (into) from.read();
      paint();
      main.scrollTop = 0;
      (narrow.matches && !to.topic ? listTitle : title).focus({ preventScroll: true });
    },
    topic: onScreen,
    refresh: () => { load(); if (place) its(place)?.read(); },
    people: load,
    seen: () => data && topicRead(onScreen()),
  };
}
