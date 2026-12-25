// 🤖 adminpeoplepage.js: Admin's People. Everyone in the space, the invites
// nobody has used yet, and each person's own page: what they're allowed to do,
// and removing them. A question is asked where the button was, never in a box
// over the page.
import { h } from "/static/dom.js";
import { avatarFace, head, repaint, row, rows } from "/static/adminrows.js";
import * as W from "/static/adminwords.js";
import { showInviteLink } from "/static/invitelink.js";

export const styles = `
.adminpage .adminsearch { margin: 0 0 16px; font-size: 16px; }
.adminwho { display: flex; align-items: center; gap: 16px; margin: 0 4px 20px; color: var(--muted); }
.adminwho p { margin: 0; }
.adminpage .admindone { margin: 0 4px 16px; color: var(--ink); }
.adminpage .admindone:empty { display: none; }
.adminpage .admindone:focus { outline: none; }
`;

const face = (bridge, p) => ({ name: p.name || "?", photo: () => bridge.photoOf(p) });

// ---- everyone ----
export function peopleList({ bridge }) {
  const search = h("input", { type: "search", class: "adminsearch", placeholder: W.SEARCH, "aria-label": W.SEARCH, autocomplete: "off" });
  const none = h("p", { class: "adminnote", role: "status" });
  const list = h("div");
  const box = h("div", null, search, none, list);
  let data = null;
  search.oninput = () => paint();
  const paint = () => {
    const q = search.value.trim().toLowerCase();
    // Their own name counts too, when the one shown is this admin's for them.
    const here = data.here.filter((p) => !q || p.name.toLowerCase().includes(q) || p.label.toLowerCase().includes(q))
      .sort((a, b) => b.me - a.me || a.name.localeCompare(b.name));
    // Nobody but whoever sent it knows the name on an invite, so a search is
    // only of people who are here.
    const waiting = q ? [] : data.waiting;
    none.textContent = here.length ? "" : W.NOMATCH;
    none.hidden = !!here.length;
    repaint(list, here.length > 0 && rows(here.map((p) => row({
      href: "#admin/people/" + p.id, face: face(bridge, p), title: p.name, tag: p.role === "admin" && "Admin",
      sub: p.me ? "You" : p.named_in ? W.namedIn(p.named_in) : data.levelsOf(p.id).join(", "),
    }))), waiting.length > 0 && [head(W.WAITING), rows(waiting.map((p) => row({
      href: "#admin/people/" + p.id, face: face(bridge, p), title: p.name || "Pending invite", sub: W.invitedAgo(p.created_at),
    })))]);
  };
  return { box, paint: (d) => { data = d; paint(); } };
}

// ---- one person ----
export function personPage({ bridge, reload, leave, qrCanvas }) {
  const who = h("div", { class: "adminwho" }), acts = h("div");
  const done = h("p", { class: "admindone", role: "status", tabindex: "-1" });
  const box = h("div", null, who, done, acts);
  let data = null, id = "", asking = false;

  // ask puts a question where the buttons were. Escape and "Cancel" put them
  // back, and so does a failure, with a line saying so.
  const ask = (key, { title, body, yes, no = "Cancel", danger }, run) => {
    asking = true;
    done.textContent = "";
    const first = title ? h("h2", { tabindex: "-1", id: "adminask" }, title) : h("p", { tabindex: "-1", id: "adminask" }, body);
    const back = (say) => {
      asking = false;
      if (say) done.textContent = say;
      paint();
      (say ? done : box.querySelector(`[data-key="${key}"]`) || done).focus();
    };
    const go = h("button", { type: "button", class: danger ? "danger" : null }, yes), keep = h("button", { type: "button", class: "secondary", onclick: () => back() }, no);
    go.onclick = async () => {
      const mine = id;
      go.disabled = keep.disabled = true;
      const say = await run();
      if (id !== mine || !asking) return; // gone to another page meanwhile
      if (say) return back(say);
      asking = false;
    };
    acts.replaceChildren(h("div", { class: "adminrows adminask", role: "group", "aria-labelledby": "adminask", onkeydown: (e) => {
      if (e.key !== "Escape" || go.disabled) return;
      e.stopPropagation();
      back();
    } }, first, title && h("p", null, body), h("div", null, go, keep)));
    first.focus();
  };

  // Each hands back the line to say, or nothing once the page has moved on.
  const failed = (r, otherwise) => (r === "last admin" ? W.LAST : r === "not joined" ? W.NOT_JOINED : otherwise);
  const setAdmin = (p, admin) => async () => {
    const r = await bridge.setAdmin(p.id, admin);
    if (r !== "ok") return failed(r, W.FAILED);
    await reload();
    return p.me ? "" : admin ? W.made(p.name) : W.undone(p.name); // undoing your own closes Admin
  };
  const remove = (p, ban) => async () => {
    const r = await bridge.removePerson(p.id, ban);
    if (r !== "ok") return failed(r, "Couldn't remove them. Try again.");
    asking = false;
    await reload();
    leave();
  };

  // once: a button that takes a moment does nothing more until it's done. It
  // isn't disabled, which would drop the focus, and the row may be drawn again
  // meanwhile, so afterwards run is told whether it's still their page.
  let busy = false;
  const once = (run) => async () => {
    if (busy) return;
    const mine = id;
    busy = true;
    try { await run(() => id === mine && box.isConnected); } finally { busy = false; }
  };
  const sorry = (words) => { done.textContent = words; done.focus(); };

  const joined = (p) => {
    const admins = data.here.filter((x) => x.role === "admin").length, levels = data.levelsOf(p.id).join(", ");
    const asks = (key, title, sub, words, run, danger) => row({ key, title, sub, danger, onclick: () => ask(key, words, run) });
    const about = [
      !p.me && row({ key: "message", title: "Message", onclick: once(async (here) => {
        if ((await bridge.messagePerson(p.id)) === false && here()) sorry("They're not accepting messages");
      }) }),
      p.named_in > 0 && row({ href: "#admin/reports", title: W.namedIn(p.named_in) }),
    ].filter(Boolean);
    return [
      about.length > 0 && rows(about),
      rows([
        row({ href: "#admin/levels", title: "Access levels", end: levels }),
        p.me ? admins > 1 && asks("role", W.SELF, null, W.ASK.self(), setAdmin(p, false))
          : p.role === "admin" ? asks("role", W.UNDO, null, W.ASK.undo(p.name), setAdmin(p, false))
            : asks("role", W.MAKE, W.MAKE_SUB, W.ASK.make(p.name), setAdmin(p, true)),
      ]),
      p.me && p.role === "admin" && admins < 2 && h("p", { class: "adminnote" }, W.LAST),
      !p.me && rows([
        asks("remove", W.REMOVE, W.REMOVE_SUB, W.ASK.remove(p.name), remove(p, false), true),
        asks("ban", W.BAN, W.BAN_SUB, W.ASK.ban(p.name), remove(p, true), true),
      ]),
    ];
  };
  const invited = (p) => rows([
    bridge.canResend(p) && row({ key: "resend", title: "Resend link", onclick: once(async (here) => {
      const minted = await bridge.resendInvite(p.id);
      if (!here()) return;
      if (!minted) return sorry("Couldn't create invite — try again.");
      box.querySelector('[data-key="resend"]')?.focus(); // where the sheet gives it back to
      showInviteLink(minted.link, "Invite", qrCanvas);
    }) }),
    row({ key: "cancel", title: W.CANCEL, danger: true, onclick: () => ask("cancel", W.ASK.cancel(), async () => {
      if (!(await bridge.cancelInvite(p.id))) return "Couldn't remove them. Try again.";
      asking = false;
      await reload();
      leave();
    }) }),
  ]);

  const find = () => data.all.find((p) => p.id === id);
  const paint = () => {
    const p = find();
    if (!p || asking) return; // never over a question that's being answered
    const sub = p.joined ? W.cameBy(p) : W.notJoined(p.created_at);
    who.replaceChildren(avatarFace(face(bridge, p), true), h("p", null, sub));
    repaint(acts, p.joined ? joined(p) : invited(p));
  };
  return {
    box,
    paint: (d) => { data = d; paint(); },
    // show turns to somebody else's page, dropping whatever was being asked.
    show: (person) => {
      if (person === id) return;
      id = person;
      asking = false;
      done.textContent = "";
      who.replaceChildren();
      acts.replaceChildren();
      if (data) paint();
    },
    name: () => { const p = data && find(); return p ? p.name || "Pending invite" : ""; },
    gone: () => !!data && !find(),
  };
}

