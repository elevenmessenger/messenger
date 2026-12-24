// 🤖 twokeys.js: someone is saving a space whose place on their list is already
// taken by another key. What they're asked, and how the page finds out whether
// the saved one still works (docs/accounts-and-recovery.md § Two keys to one
// space). The words and the rules are pure (home/test/twokeys.test.mjs); in a
// real browser: home/test/two-keys.browser.mjs. enroll.js is the page.
//
// Two rules hold it up. Nobody's saved key is ever replaced without their
// say-so, not even one that has stopped working: anyone can make a link to this
// page, and the key it brings could be somebody else's. And the list's token
// goes to the space it was saved for and nowhere else.
import { h } from "./dom.js";
import { spaceName } from "./serverlist.js";

const PATIENCE_MS = 5000; // for both answers together; after that it's "can't tell"

// {space} is the space's name as the list has it, {Space} the same at the start
// of a sentence. Never the name in the link.
export const TWO_KEYS_WORDS = {
  two: {
    title: "Your account already has another way into {space}",
    body: "You’ve joined {space} twice, as two different members. Your Eleven account keeps one of them, and each opens only its own chats.",
    loss: "If you replace the saved one and no other device has it, you lose its chats for good. This can’t be undone.",
    keep: "Keep the saved one",
    replace: "Replace it with this one",
  },
  dead: {
    title: "The way into {space} you saved has stopped working",
    body: "{Space} has signed that one out, so it can’t get you back in. The one in this browser works. Save it in its place and you can come back any time.",
    keep: "Keep the old one",
    replace: "Save this one instead",
  },
  // The same member, but the two copies don't have the same post-quantum key.
  // Nothing makes those yet, so these are the words the page has always had.
  same: {
    title: "Keep your access to this chat",
    body: "You already have “{space}” saved. Replace your saved access to it? What you have now will be overwritten.",
    keep: "Keep what I have",
    replace: "Replace my saved access",
  },
  kept: {
    title: "Kept the saved one",
    body: "Nothing has changed in your account. This browser’s way into {space} isn’t saved, so signing out of {space} here could lose it.",
    back: "Back to {space}",
    close: "You can close this tab and return to Eleven.",
  },
};

export function wordsFor(which, saved) {
  const name = spaceName(saved), fill = { space: name || "this space", Space: name || "This space" };
  return Object.fromEntries(Object.entries(TWO_KEYS_WORDS[which])
    .map(([k, text]) => [k, text.replace(/\{(space|Space)\}/g, (_, at) => fill[at])]));
}

// originOf: where a saved address leads, or "" if it isn't a web address.
export function originOf(url) {
  try {
    const u = new URL(url);
    return u.protocol === "https:" || u.protocol === "http:" ? u.origin : "";
  } catch { return ""; }
}

// plainOrigin: the same, but only for an ordinary host. A URL's host may hold
// characters that mean something else in a page's connection rules: "https://*"
// is any site at all, and what follows a ";" is another rule.
export function plainOrigin(url) {
  const origin = originOf(url);
  return /^https?:\/\/[a-z0-9.-]+(:\d+)?$/.test(origin) ? origin : "";
}

// limitTo is the rule for this page's connections: home, and that one space if
// it has an ordinary address.
export const limitTo = (url) => `connect-src 'self' ${plainOrigin(url)}`.trim();

// limitConnections: from here on this page can reach home and that one space,
// and nothing else. The server can't name the space in its own policy, because
// the address is in the part of the link it never sees (pages.go serveEnroll).
export function limitConnections(url) {
  document.head.append(h("meta", { "http-equiv": "Content-Security-Policy", content: limitTo(url) }));
}

// ask: does the space at `origin` still know this token? "yes", "no" only in
// the space's own words, or "" for anything else.
async function ask(origin, token, { fetch, signal }) {
  try {
    const u = new URL("/api/me", origin);
    u.searchParams.set("token", token);
    const r = await fetch(u.href, { credentials: "omit", cache: "no-store", redirect: "error", referrerPolicy: "no-referrer", signal });
    const says = await r.json();
    if (r.status === 200 && says && says.user_id) return "yes";
    if (r.status === 403 && says && says.error === "not a member") return "no";
  } catch { /* asleep, offline, too old to answer us, or not a space at all */ }
  return "";
}

// savedHasStopped: the key on the list no longer gets them in, and the one
// being saved does. The browser asks the space itself, so home's server never
// hears of it. The link's own key goes first: unless it's a member's, the space
// isn't told whose list this is.
export async function savedHasStopped(saved, entry, { fetch = globalThis.fetch, patience = PATIENCE_MS } = {}) {
  const origin = plainOrigin(saved.url), old = saved.credentials.token, brought = entry.credentials.token;
  if (!origin || saved.url !== entry.url || old === brought) return false;
  const opts = { fetch, signal: AbortSignal.timeout(patience) };
  return await ask(origin, brought, opts) === "yes" && await ask(origin, old, opts) === "no";
}

// askWhich puts the question on the card and resolves true for "replace". Then
// the card is as it was, so if saving fails they can press Save again.
export function askWhich({ which, saved, card, title, body, actions, name }) {
  const w = wordsFor(which, saved), before = { title: title.textContent, body: body.textContent, name: name.textContent, actions: [...actions.childNodes] };
  return new Promise((resolve) => {
    const settle = (replace) => {
      actions.querySelectorAll("button").forEach((b) => { b.disabled = true; });
      if (replace) {
        title.textContent = before.title; body.textContent = before.body; name.textContent = before.name;
        actions.replaceChildren(...before.actions);
        for (const a of ["role", "aria-labelledby", "aria-describedby"]) card.removeAttribute(a);
        title.removeAttribute("tabindex");
      }
      resolve(replace);
    };
    const button = (cls, text, replace) => h("button", { type: "button", class: cls, onclick: () => settle(replace) }, text);
    const stopped = which === "dead";
    const keep = button(stopped ? "secondary" : "", w.keep, false);
    const swap = button(stopped ? "" : "secondary replaces", w.replace, true);
    title.textContent = w.title;
    body.textContent = w.body;
    name.textContent = spaceName(saved) || "This space"; // the list's name for it, not the link's
    actions.replaceChildren(...[w.loss && h("p", { class: "loss", id: "enroll-loss" }, w.loss), ...(stopped ? [swap, keep] : [keep, swap])].filter(Boolean));
    card.setAttribute("role", "alertdialog");
    card.setAttribute("aria-labelledby", title.id);
    card.setAttribute("aria-describedby", [body.id, w.loss && "enroll-loss"].filter(Boolean).join(" "));
    // Pressing Enter straight away must never replace anything.
    if (stopped) focusOn(title); else keep.focus();
  });
}

// showKept: what they have now, and the way back. It goes to the address on the
// list: the link can name any other page to return to.
export function showKept({ saved, close, title, body, actions, go = (url) => location.replace(url) }) {
  const w = wordsFor("kept", saved);
  title.textContent = w.title;
  body.textContent = w.body;
  actions.replaceChildren(close ? h("p", null, w.close) : h("button", { type: "button", onclick: () => go(originOf(saved.url) + "/") }, w.back));
  focusOn(title);
}

function focusOn(title) {
  title.tabIndex = -1;
  title.focus();
}
