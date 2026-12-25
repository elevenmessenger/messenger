// 🤖 adminpage.js: Admin as a page of its own. Its topics sit down the side,
// and on a phone they're a list that opens one at a time. It's fetched the
// first time an admin opens it (adminway.js).
//
// The settings themselves are adminpanel.js, the same ones Admin's chat still
// shows. They're drawn once and the page shows one topic's sections at a time,
// so half-written text is still there after a look at another topic.
import { styles as panelStyles, render } from "/static/adminpanel.js";
import { backToChats } from "/static/adminway.js";
import { TOPICS } from "/static/admintopics.js";
import { injectStyles } from "/static/appmount.js";
import { h } from "/static/dom.js";
import { ICON_CHEVRON_LEFT } from "/static/icons.js";
import { qrCanvas } from "/static/qrcode.js";

const NARROW = "(max-width: 720px)"; // where the chats go to one column too

const styles = `
.adminpage-side { width: 256px; flex: none; overflow-y: auto; background: var(--panel); border-right: 1px solid var(--border); padding: 12px 10px calc(16px + env(safe-area-inset-bottom, 0px)) calc(10px + env(safe-area-inset-left, 0px)); }
.adminpage h1 { margin: 0; font-size: 26px; line-height: 1.2; letter-spacing: -0.01em; overflow-wrap: anywhere; }
.adminpage-side h1 { font-size: 20px; margin: 12px 10px 12px; }
.adminpage-side a { display: flex; align-items: center; gap: 8px; min-height: 42px; padding: 8px 12px; border-radius: 10px; color: var(--ink); text-decoration: none; font-size: 15px; line-height: 1.25; }
.adminpage-side a span { flex: 1; }
.adminpage-side a svg { display: none; }
.adminpage-side a:hover { background: color-mix(in srgb, var(--ink) 6%, transparent); }
.adminpage-side a[aria-current] { background: color-mix(in srgb, var(--accent) 18%, transparent); box-shadow: inset 3px 0 0 var(--accent); font-weight: 600; }
.adminpage-main { flex: 1; min-width: 0; overflow-y: auto; }
.adminpage-in { max-width: 740px; padding: 32px calc(40px + env(safe-area-inset-right, 0px)) calc(56px + env(safe-area-inset-bottom, 0px)) 40px; }
.adminpage-up { display: none; }
/* The panel's sections were drawn for a narrow column in small capitals. */
.adminpage .admin-root { max-width: none; margin: 0; padding: 18px 0 0; }
.adminpage .admin-group { border-top: 0; margin: 0 0 18px; padding: 18px 20px; background: var(--panel); border: 1px solid var(--border); border-radius: 14px; }
.adminpage .admin-eyebrow { font-size: 16px; font-weight: 600; letter-spacing: 0; text-transform: none; color: var(--ink); }
.adminpage .admin-status:empty { display: none; }
.adminpage summary { padding: 8px 0; }
.adminpage .admin-newlink input { flex-basis: 100%; }
.adminpage .admin-preview { box-shadow: none; border-color: var(--border); border-radius: 14px; }
.adminpage .admin-preview-caption { margin-bottom: 20px; }
.adminpage .admin-report-when { font-size: 12px; }
@media (max-width: 720px) {
  .adminpage-side { width: 100%; border: 0; background: none; padding-top: calc(8px + env(safe-area-inset-top, 0px)); padding-right: calc(10px + env(safe-area-inset-right, 0px)); }
  .adminpage-side h1 { font-size: 30px; margin: 6px 10px 14px; }
  .adminpage-side ul { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; overflow: hidden; }
  .adminpage-side li + li { border-top: 1px solid var(--border); }
  .adminpage-side a { min-height: 52px; padding: 10px 16px; font-size: 17px; border-radius: 0; }
  .adminpage-side a:focus-visible { outline-offset: -3px; }
  .adminpage-side a svg { display: block; width: 18px; height: 18px; color: var(--muted); transform: rotate(180deg); }
  .adminpage-in { padding: calc(8px + env(safe-area-inset-top, 0px)) 16px calc(40px + env(safe-area-inset-bottom, 0px)); }
  .adminpage-main h1 { font-size: 30px; margin: 6px 4px 0; }
  .adminpage-up { display: inline-flex; align-items: center; gap: 4px; min-height: 44px; padding: 6px 12px 6px 0; color: var(--ink); text-decoration: none; font-size: 17px; }
  .adminpage-up svg { width: 22px; height: 22px; }
  .adminpage .admin-group { padding: 16px; }
  .adminpage[data-topic=""] .adminpage-main, .adminpage:not([data-topic=""]) .adminpage-side { display: none; }
}
`;

const chevron = () => {
  const s = h("i", { "aria-hidden": "true", style: "display:contents" });
  s.innerHTML = ICON_CHEVRON_LEFT; // static, in-code
  return s;
};

export function mount(page) {
  injectStyles("admin-ui", panelStyles);
  injectStyles("adminpage", styles);

  const links = TOPICS.map((t) => h("a", { href: "#admin/" + t.id, "data-topic": t.id }, h("span", null, t.title), chevron()));
  const listTitle = h("h1", { tabindex: "-1" }, "Admin");
  const side = h("nav", { class: "adminpage-side", "aria-label": "Admin" },
    backToChats(), listTitle, h("ul", { style: "list-style:none;margin:0;padding:0" }, links.map((a) => h("li", null, a))));
  const title = h("h1", { tabindex: "-1" });
  const settings = h("div");
  const main = h("main", { class: "adminpage-main" }, h("div", { class: "adminpage-in" },
    h("a", { class: "adminpage-up", href: "#admin" }, chevron(), "Admin"), title, settings));
  page.append(side, main);

  // No thread behind it, so no ctx.threadId: release notes are posted when
  // Admin's own chat is opened.
  const refresh = render({}, settings, { imports: { qrCanvas } });

  const narrow = matchMedia(NARROW);
  let asked = null;
  const paint = () => {
    // Beside the list there's always a topic showing: the first, until one is
    // chosen.
    const at = TOPICS.find((t) => t.id === asked) || TOPICS[0];
    page.dataset.topic = asked;
    title.textContent = at.title;
    for (const a of links) {
      if (a.dataset.topic === at.id && !(narrow.matches && !asked)) a.setAttribute("aria-current", "page");
      else a.removeAttribute("aria-current");
    }
    for (const part of settings.querySelectorAll(".admin-root > *")) {
      part.hidden = part.dataset.topic !== at.id;
      const own = part.querySelector(":scope > h2");
      if (own) own.hidden = own.textContent === at.title; // the page has just said it
    }
  };
  narrow.addEventListener("change", () => page.isConnected && paint());

  return {
    show: (topic) => {
      if (topic === asked) return;
      asked = topic;
      paint();
      main.scrollTop = 0;
      (narrow.matches && !topic ? listTitle : title).focus({ preventScroll: true });
    },
    refresh,
  };
}
