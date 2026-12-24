// 🤖 What someone is asked before this browser signs out of a space
// (docs/accounts-and-recovery.md § Each browser has its own token). Five
// answers to one question: how would they get back in?
//
//   saved      home has just confirmed a save of this very key, so they can
//              come back.
//   again      it did so before. They may have started fresh since, or removed
//              the space from their list, and the space can't ask: that would
//              tell home who is in which space. So it offers to save first.
//   away       the space has already signed this browser out. The key it holds
//              opens nothing now, on this browser or on their list, so there's
//              nothing to save and no way back but a new invite.
//   only       the space knows of nowhere else the key could be.
//   elsewhere  everything in between, including "can't tell": it makes neither
//              of the other two promises, and offers to save first.

import { h } from "./dom.js";
import { turnedAway } from "./turnedaway.js";

const WAIT_MS = 4000; // for the space's answer; after that it's "can't tell"

// signOutCase is the rule, pure. onlyHere is the space's only_here
// (keyOnlyHere, owntoken.go), and only a plain `true` counts. claimed: this
// browser was told it had saved, by a record that doesn't say whose key it was.
export function signOutCase({ away, saved, justSaved, claimed, onlyHere }) {
  if (away) return "away";
  if (saved) return justSaved ? "saved" : "again";
  return onlyHere === true && !claimed ? "only" : "elsewhere";
}

export const SIGN_OUT_WORDS = {
  saved: {
    title: "Sign out of this space?",
    body: "This signs out this browser only. The space is saved to your Eleven account, so sign in with Eleven whenever you want to come back.",
  },
  again: {
    title: "Sign out of this space?",
    body: "Only this browser will be signed out. To come back, sign in with Eleven and pick this space from your list. Not sure it’s on your list? Save it to your Eleven account first.",
  },
  away: {
    title: "Sign out of this space?",
    body: "You’ve already been signed out of this space. If you sign out here too, the chats kept in this browser will be removed. To come back, ask one of its admins for a new invite.",
  },
  elsewhere: {
    title: "Sign out of this space?",
    body: "This space isn’t saved to your Eleven account. To come back here, you’d need to add this browser again from another device that’s signed in.",
  },
  only: {
    title: "Sign out of your only device?",
    body: "The key to your chats is only on this device. If you sign out, you’ll lose access to them for good. Save a way back in first.",
  },
};

async function onlyHere(session) {
  try {
    const res = await fetch(`/api/me?token=${encodeURIComponent(session.token)}`, { signal: AbortSignal.timeout(WAIT_MS) });
    return res.ok && (await res.json()).only_here === true;
  } catch { return false; }
}

let asking = false; // one sheet, however often the item is pressed while we wait

// save: the ways back in, to pick from. saveAgain: straight to home's save page.
export async function askSignOut({ session, saved, justSaved, claimed, modal, save, saveAgain, signOut }) {
  if (asking) return;
  asking = true;
  try {
    const here = !saved && !turnedAway() && await onlyHere(session);
    const which = signOutCase({ away: turnedAway(), saved, justSaved, claimed, onlyHere: here });
    const { title, body } = SIGN_OUT_WORDS[which];
    const backdrop = modal();
    const button = (cls, text, then) => h("button", { class: cls, type: "button", onclick: () => { backdrop.close(); if (then) then(); } }, text);
    const cancel = button("linkish", "Cancel");
    const plain = [button("danger-fill", "Sign out", signOut), button("secondary", "Cancel")];
    const card = backdrop.querySelector(".sheet");
    card.setAttribute("aria-labelledby", "signout-title");
    card.setAttribute("aria-describedby", "signout-body");
    card.append(
      h("h2", { id: "signout-title" }, title),
      h("p", { class: "sub", id: "signout-body" }, body),
      h("div", { class: "sheet-acts" }, {
        saved: plain, away: plain,
        again: [button("danger-fill", "Sign out", signOut), button("secondary", "Save to your Eleven account", saveAgain), cancel],
      }[which] || [button("", "Save a way back in", save), button("secondary", "Sign out anyway", signOut), cancel]));
    // Enter straight after opening must not sign anyone out.
    if (saved || which === "away") card.querySelector(".sheet-acts").lastChild.focus();
  } finally { asking = false; }
}
