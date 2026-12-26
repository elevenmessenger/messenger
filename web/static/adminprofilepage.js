// 🤖 adminprofilepage.js: Admin's Name and photo. What the space is called, its
// photo, who to contact, the invitation people get, and whether all that is
// sealed (docs/no-plaintext.md). The bridge does the locking.
import { h } from "/static/dom.js";
import { head, orSay, row, rows, switchRow } from "/static/adminrows.js";
import { FAILED } from "/static/adminwords.js";
import * as S from "/static/adminspacewords.js";

export const FORM = "adminprofile"; // so "Save" can be up beside the title

export const styles = `
.adminphoto { display: flex; flex-wrap: wrap; align-items: center; gap: 8px 14px; margin: 0 4px 20px; }
.adminphoto img, .adminphoto > span { flex: none; box-sizing: border-box; width: 64px; height: 64px; border-radius: 16px; object-fit: cover; }
.adminphoto > span { display: grid; place-items: center; font-size: 30px; background: var(--panel); border: 1px solid var(--border); }
.adminphoto div { display: flex; flex-wrap: wrap; gap: 6px 10px; }
.adminpage .adminphoto button { min-height: 40px; }
.admindescribe { margin: 0 0 20px; padding: 14px 16px; background: var(--panel); border: 1px solid var(--border); border-radius: 14px; }
.admindescribe label { display: block; margin: 0 0 6px; font-size: 15px; font-weight: 600; }
.adminpage .admindescribe input { margin: 0 0 12px; font-size: 16px; }
.admindescribe div { display: flex; flex-wrap: wrap; gap: 10px; }
.adminpage .adminform textarea { resize: vertical; min-height: 88px; line-height: 1.4; }
.adminpage .adminform > .adminhead { margin-top: 8px; font-size: 16px; }
.adminpage .adminform > .adminnote { margin-top: -8px; }
.adminpage .adminprofile-invite { margin: -8px 0 24px; }
`;

// pageStore holds what read gives back, such as the space's settings, read when
// a page that shows them is opened. put is a change that worked: it's shown at once, and what was being
// read meanwhile may be from before it.
export function pageStore({ read, changed }) {
  let turn = 0;
  const store = { got: null, failed: false, read: async () => {
    const mine = ++turn;
    const got = await orSay(read(), () => {
      if (store.got) return;
      store.failed = true;
      changed();
    });
    if (mine !== turn && (store.got || !got)) return; // an older read is only better than nothing
    store.failed = !got;
    if (got) store.got = got;
    changed();
  }, put: (patch) => {
    turn++;
    Object.assign(store.got, patch);
    changed();
    store.read();
  } };
  return store;
}

export function profilePage({ bridge, store }) {
  const done = h("p", { class: "admindone", role: "status" });
  const say = (words) => { done.textContent = words; };

  // ---- the photo ----
  const photo = h("img", { alt: "", hidden: true }), glyph = h("span", { "aria-hidden": "true" }, "💬");
  const inviteImg = h("img", { class: "admin-preview-photo", alt: "", hidden: true }), inviteGlyph = h("div", { class: "admin-preview-glyph", "aria-hidden": "true" }, "💬");
  const change = h("button", { type: "button", class: "secondary" }), describe = h("button", { type: "button", class: "secondary", "aria-expanded": "false" }, S.DESCRIBE);
  const remove = h("button", { type: "button", class: "secondary danger", "aria-label": "Remove photo" }, "Remove");
  const alt = h("input", { type: "text", id: "adminphoto-alt", maxlength: "300", autocomplete: "off" });
  const describing = h("form", { class: "admindescribe", hidden: true }, h("label", { for: "adminphoto-alt" }, S.DESCRIBE_BOX), alt,
    h("div", null, h("button", { type: "submit" }, "Save"), h("button", { type: "button", class: "secondary", onclick: () => open(false) }, "Cancel")));
  let shown = null; // the photo that's on screen: whether there is one, which, and whether it's sealed
  let turn = 0;

  const open = (yes) => {
    describing.hidden = !yes;
    describe.setAttribute("aria-expanded", String(yes));
    if (yes) { alt.value = store.got.avatarAlt; alt.focus(); } else describe.focus();
  };
  describe.onclick = () => open(describing.hidden);
  describing.onkeydown = (e) => {
    if (e.key !== "Escape" || e.isComposing) return;
    e.stopPropagation();
    open(false);
  };
  // busy: one change to the photo at a time.
  let busy = false;
  const once = (run) => async () => {
    if (busy) return;
    busy = true;
    say("");
    try { await run(); } finally { busy = false; }
  };
  describing.onsubmit = (e) => {
    e.preventDefault();
    once(async () => {
      const words = alt.value.trim();
      if (!(await bridge.setAvatarAlt(words))) return say(FAILED);
      open(false);
      store.put({ avatarAlt: words });
      say(S.SAVED);
    })();
  };
  change.onclick = once(async () => {
    // The description goes with the photo, or a new one would lose it.
    const r = await bridge.pickServerPhoto(store.got.avatarAlt);
    if (!r) return r === false && say(FAILED); // null: nothing was chosen
    shown = null;
    store.put({ avatar: true });
    say("Photo saved.");
  });
  remove.onclick = once(async () => {
    if (!(await bridge.removeServerPhoto())) return say("Couldn't remove the photo.");
    describing.hidden = true;
    describe.setAttribute("aria-expanded", "false");
    store.put({ avatar: false, avatarAlt: "" });
    change.focus(); // this button goes
    say("Photo removed.");
  });

  const paintPhoto = async ({ avatar, avatarAt, sealed }) => {
    const now = `${avatar} ${avatarAt} ${sealed}`;
    if (now === shown) return;
    shown = now;
    const mine = ++turn;
    const url = avatar && (await bridge.serverAvatarURL());
    if (mine !== turn) return;
    if (avatar && !url) shown = null; // it couldn't be opened: try again next time
    for (const [img, none] of [[photo, glyph], [inviteImg, inviteGlyph]]) {
      if (url) img.src = url;
      img.hidden = !url;
      none.hidden = !!url;
    }
  };

  // ---- the words ----
  const input = (id, attrs, tag = "input") => h(tag, { id: "adminprofile-" + id, autocomplete: "off", oninput: () => invitation(), ...attrs });
  const fields = {
    name: input("name", { type: "text", maxlength: "60" }),
    description: input("about", { rows: "3", maxlength: "500", placeholder: "What is this space? Members and the people they invite can read this." }, "textarea"),
    contact: input("contact", { type: "text", maxlength: "60" }),
    email: input("email", { type: "email", maxlength: "120" }),
  };
  const label = (key, words) => h("label", { for: fields[key].id }, words);
  const form = h("form", { class: "adminform", id: FORM, novalidate: true },
    label("name", "Name"), fields.name, label("description", "Description"), fields.description,
    h("h2", { class: "adminhead", id: "adminprofile-who" }, S.CONTACT),
    h("div", { role: "group", "aria-labelledby": "adminprofile-who", class: "adminform" }, label("contact", "Name"), fields.contact, label("email", "Email"), fields.email),
    h("p", { class: "adminnote" }, S.CONTACT_FOOT));
  // was: what each field had in it when it was last filled in. One that's
  // different has been written in, so it's saved, and never filled in again.
  const was = { name: "", description: "", contact: "", email: "" };
  const mine = (key) => fields[key].value.trim() !== was[key];
  let saving = false;
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (saving) return;
    say("");
    const patch = {};
    for (const key of Object.keys(fields)) if (mine(key)) patch[key] = fields[key].value.trim();
    if (!S.valid(patch)) return say(S.INVALID);
    saving = true;
    const r = Object.keys(patch).length ? await bridge.saveSpace(patch) : "ok";
    saving = false;
    if (r !== "ok") return say(r === "invalid" ? S.INVALID : FAILED);
    Object.assign(was, patch);
    store.put(patch);
    say(S.SAVED);
  };

  // ---- the invitation, as it's being written (web/pages/join.html) ----
  const called = h("div", { class: "admin-preview-title" }), about = h("div", { class: "admin-preview-desc" });
  const preview = h("div", { class: "admin-preview adminprofile-invite", id: "adminprofile-invite", hidden: true }, inviteGlyph, inviteImg, called, h("div", { class: "admin-preview-sub" }, "Private, end-to-end encrypted chat."), about);
  const invitation = () => {
    called.textContent = `You're invited to ${fields.name.value.trim() || "your space"}`;
    about.textContent = fields.description.value.trim();
    about.hidden = !about.textContent;
  };
  const see = rows([row({ key: "see", title: S.SEE, sub: S.SEE_SUB, onclick: (e) => {
    preview.hidden = !preview.hidden;
    e.currentTarget.setAttribute("aria-expanded", String(!preview.hidden));
  } })]);
  see.querySelector("button").setAttribute("aria-expanded", "false");
  see.querySelector("button").setAttribute("aria-controls", preview.id);

  // ---- sealing it ----
  const seal = h("input", { type: "checkbox", role: "switch", "data-key": "seal" });
  let sealing = false; // what's read meanwhile is from before
  seal.onchange = async () => {
    const want = seal.checked;
    say("");
    seal.disabled = sealing = true;
    const r = await (want ? bridge.brandingSeal() : bridge.brandingUnseal());
    seal.disabled = sealing = false;
    seal.focus(); // being disabled took it away
    if (r !== "ok") { seal.checked = !want; return say(FAILED); }
    store.put(want ? { sealed: true } : { sealed: false, avatar: false }); // unsealing can't bring the photo back
    say(want ? S.SEALED : S.UNSEALED);
  };

  // What Eleven hosts tells the cloud its name (internal/messenger/spacestats.go).
  const box = h("div", null, done, h("div", { class: "adminphoto" }, photo, glyph, h("div", null, change, describe, remove)), describing, form, see, preview,
    head("Privacy"), rows([switchRow(seal, S.SEAL)]), h("p", { class: "adminnote" }, S.SEAL_FOOT, window.__entitlement && " " + S.SEAL_HOSTED));

  return {
    box,
    show: () => say(""),
    paint: () => {
      const { got } = store;
      for (const [key, el] of Object.entries(fields)) if (!mine(key) && !saving) el.value = was[key] = got[key];
      invitation();
      photo.alt = inviteImg.alt = got.avatarAlt;
      change.textContent = got.avatar ? "Change photo" : "Upload photo";
      describe.hidden = remove.hidden = !got.avatar;
      if (!sealing) seal.checked = got.sealed;
      paintPhoto(got);
    },
  };
}
