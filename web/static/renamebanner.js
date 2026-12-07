// 🤖 The DM rename banner (#577), split out of groupactions.js because it
// paints on every thread open, so it has to be loaded at boot. The rest of
// groupactions.js (the thread ⋮ menu) is fetched on first use.
import { verbs } from "/static/shellverbs.js";
import { roster, myUserId, nicknames, embed } from "/static/shellstate.js";
import { renameNotice } from "/static/ui.js";

// A DM partner renamed themself while I hold my own name for them (#577): a
// slim inline row between the header and the feed — occupying layout space,
// never floating — offering the choice once. Clears itself when there's
// nothing to ask (no nickname, acknowledged, or not a DM; the person's profile
// card — today opened from your DM's header — shows the same choice).
export function updateRenameBanner(t) {
  // Never inside a native webview: the rename prompt is native chrome's job
  // there (RenameBanner.swift), and the embed can't persist a choice anyway
  // (no userPriv — a tap would fake-succeed and desync from native).
  if (embed) return;
  const view = document.getElementById("thread-view");
  if (!view) return;
  let bar = document.getElementById("rename-banner");
  let notice = null;
  let other = null;
  if (t && t.kind === "dm") {
    other = (t.members || []).find((uid) => uid !== myUserId);
    const e = roster.find((x) => x.user_id === other);
    notice = renameNotice(nicknames[other], e && e.label);
  }
  if (!notice) {
    if (bar) bar.remove();
    return;
  }
  if (!bar) {
    bar = document.createElement("div");
    bar.id = "rename-banner";
    bar.className = "rename-banner";
    // A polite live region: the row appears mid-conversation, so AT users are
    // told the choice exists without focus being stolen from the composer.
    bar.setAttribute("role", "status");
    view.insertBefore(bar, document.getElementById("app-surface"));
  }
  bar.textContent = "";
  bar.appendChild(renameLine(notice));
  // Choosing removes the bar (and the focused button with it) — hand focus to
  // the composer so keyboard users aren't dropped onto <body>.
  const choose = async (keepMine) => {
    await verbs.resolveRename(other, keepMine);
    const box = view.querySelector(".chatapp-root .composer .composer-input");
    if (box) box.focus();
  };
  for (const b of renameChoices(notice, choose)) bar.appendChild(b);
}

// "<from> now goes by <to>" with the two NAMES carrying the weight — the
// emphasis encodes which words matter; the sentence around them stays plain.
export function renameLine(notice) {
  const msg = document.createElement("span");
  msg.className = "rename-msg";
  const from = document.createElement("span");
  from.className = "rename-name";
  from.textContent = notice.from;
  const to = document.createElement("span");
  to.className = "rename-name";
  to.textContent = notice.to;
  msg.appendChild(from);
  msg.appendChild(document.createTextNode(" now goes by "));
  msg.appendChild(to);
  return msg;
}

// The keep/adopt pair, in the app's one-tap-decision shape (action chips).
// choose(keepMine) resolves; both surfaces (banner + profile card) share this.
export function renameChoices(notice, choose) {
  const use = document.createElement("button");
  use.className = "action-chip";
  use.textContent = `Use ${notice.to}`;
  use.onclick = () => choose(false);
  const keep = document.createElement("button");
  keep.className = "action-chip";
  keep.textContent = `Keep ${notice.from}`;
  keep.onclick = () => choose(true);
  return [use, keep];
}
