// 🤖 removeperson.js: removing someone from the whole space, from their profile
// card or from the ⋮ menu of your chat with them. The words are the ones on
// Admin's People page, so one press says the same thing wherever it's made.
// Showing any of it is a nicety: the server asks again who's an admin.
import { h } from "/static/dom.js";
import * as W from "/static/adminwords.js";
import { nicknames, roster, threads } from "/static/shellstate.js";
import { verbs } from "/static/shellverbs.js";
import { displayNameFor } from "/static/ui.js";

const nameOf = (uid) => {
  const e = roster.find((x) => x.user_id === uid);
  return e && (displayNameFor(nicknames[uid], e.label) || "them");
};

// removeButtons are the two on a profile card. Each opens its question.
export function removeButtons(ask) {
  const button = (title, sub, ban) => h("button", { type: "button", class: "danger", onclick: (e) => {
    e.currentTarget.focus(); // Safari doesn't on a click, and it's where the sheet gives it back to
    ask(ban);
  } }, title, h("small", null, sub));
  return h("div", { class: "removeperson" }, button(W.REMOVE, W.REMOVE_SUB, false), button(W.BAN, W.BAN_SUB, true));
}

// askRemove asks first, in a sheet of its own. closeThread puts away a chat, and
// onDone runs once they're gone.
export function askRemove(uid, { ban = false, closeThread, onDone }) {
  const who = nameOf(uid);
  if (!who) return;
  const { body, yes } = ban ? W.ASK.ban(who) : W.ASK.remove(who);
  const backdrop = verbs.modal(), card = backdrop.querySelector(".sheet");
  const problem = h("p", { class: "sheet-error", role: "status" });
  const cancel = h("button", { type: "button", class: "secondary", onclick: () => working || backdrop.close() }, "Cancel");

  // While it's being done the buttons do nothing. They aren't disabled, which
  // would drop the focus, and the sheet stays, so a failure is always seen.
  let working = false;
  const go = h("button", { type: "button", class: "danger-fill", onclick: async () => {
    if (working) return;
    working = true;
    card.setAttribute("aria-busy", "true");
    problem.textContent = "";
    const ok = await (ban ? verbs.banFromSpace(uid) : verbs.removeFromSpace(uid)).catch(() => false);
    working = false;
    card.removeAttribute("aria-busy");
    if (!ok) {
      problem.textContent = ban ? W.BAN_FAILED : W.REMOVE_FAILED;
      return;
    }
    // A chat with only them in it would be left with nobody's name on it.
    const dm = threads.find((t) => t.kind === "dm" && (t.members || []).includes(uid));
    if (dm) closeThread(dm.id);
    backdrop.close();
    if (onDone) onDone();
    verbs.renderThreadList();
    verbs.renderActiveSurfaces();
  } }, yes);

  // Escape is for this sheet only, not for the profile card under it.
  backdrop.addEventListener("keydown", (e) => {
    if (e.key !== "Escape" || e.isComposing) return;
    e.stopPropagation();
    if (!working) backdrop.close();
  });
  backdrop.addEventListener("click", (e) => { if (working && e.target === backdrop) e.stopImmediatePropagation(); }, true);

  card.setAttribute("aria-labelledby", "removeask");
  card.append(h("p", { id: "removeask" }, body), problem, h("div", { class: "sheet-acts" }, go, cancel));
  cancel.focus(); // so that a stray Enter removes nobody
}
