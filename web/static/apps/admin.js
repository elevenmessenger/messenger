// The Admin app — the in-app replacement for the /admin console page
// (docs/conversational-onboarding.md §2). Admin-only: it's system-scope (never
// offered in the Apps menu); the ways in are the `/admin` command and the setup
// conversation's "Open admin" chip, both gated on the caller's role.
//
// Like the setup conversation (and unlike ordinary mini-apps), this is a
// HOST-OWNED surface: instance settings are real server state, not thread
// events, so everything reads and writes through the host bridge
// (setSetupBridge in shell.js) — the app itself holds no tokens and no fetch
// calls of its own. Its thread's event log stays empty by design.
import { defineApp, setupBridge, registerFloorCommand, openAppThread } from "../apps.js";

// /admin works from any chat (like /tutorial): gated on the caller's role, it
// answers in place for non-admins and opens the panel for admins.
registerFloorCommand("/admin", {
  desc: "Open the admin panel (admins only)",
  run: async (_args, _threadId, reply) => {
    const bridge = setupBridge();
    if (!bridge || !(await bridge.isAdmin())) {
      reply({ text: "Only this space's admins can open the admin panel." });
      return;
    }
    openAppThread("admin");
  },
});

export const app = defineApp({
  name: "admin",
  title: "Admin",
  glyph: "🛠️",
  scope: "system",
  snapshot: false,
  initialState: () => ({}),
  events: {},

  styles: `
.admin-root { max-width: 560px; margin: 0 auto; padding: 20px 16px 40px; display: flex; flex-direction: column; gap: 22px; }
.admin-section { border: 1px solid var(--border); border-radius: 14px; padding: 14px 16px; }
.admin-section h2 { margin: 0 0 10px; font-size: 0.95rem; }
.admin-row { display: flex; gap: 8px; align-items: center; margin: 8px 0; flex-wrap: wrap; }
.admin-row label { flex: 0 0 110px; font-size: 14px; color: var(--muted); }
.admin-row input[type="text"], .admin-row input[type="email"] {
  flex: 1 1 160px; min-width: 0; font: inherit; padding: 7px 10px;
  border: 1px solid var(--border); border-radius: 8px; background: transparent; color: var(--ink);
}
.admin-row button { flex: none; }
.admin-status { font-size: 13px; color: var(--muted); min-height: 1.2em; }
.admin-photo { width: 72px; height: 72px; border-radius: 12px; object-fit: cover; border: 1px solid var(--border); }
.admin-person { display: flex; gap: 8px; align-items: baseline; padding: 6px 0; border-bottom: 1px solid var(--border); font-size: 14px; }
.admin-person:last-child { border-bottom: 0; }
.admin-person .who { flex: 1 1 auto; overflow-wrap: anywhere; }
.admin-switch-label { display: flex; align-items: center; gap: 10px; cursor: pointer; font-size: 14px; }
.admin-switch { position: relative; width: 42px; height: 26px; flex: none; }
.admin-switch input { position: absolute; inset: 0; margin: 0; opacity: 0; cursor: pointer; }
.admin-switch .knob {
  position: absolute; inset: 0; border-radius: 999px; pointer-events: none;
  background: color-mix(in srgb, var(--ink) 22%, transparent); transition: background 0.15s ease;
}
.admin-switch .knob::after {
  content: ""; position: absolute; top: 3px; left: 3px; width: 20px; height: 20px;
  border-radius: 50%; background: #fff; box-shadow: 0 1px 3px rgba(0, 0, 0, 0.25); transition: left 0.15s ease;
}
.admin-switch input:checked + .knob { background: var(--accent); }
.admin-switch input:checked + .knob::after { left: 19px; }
@media (prefers-reduced-motion: reduce) {
  .admin-switch .knob, .admin-switch .knob::after { transition: none; }
}
.admin-role { font-size: 11px; font-weight: 600; letter-spacing: 0.03em; color: var(--accent); }
.admin-invite-link { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; overflow-wrap: anywhere; }
`,

  // Full-pane takeover. render() is sync; the data arrives via the bridge, so
  // each section draws its skeleton and fills itself in.
  render(state, el, ctx) {
    const bridge = setupBridge();
    const root = document.createElement("div");
    root.className = "admin-root";
    el.appendChild(root);
    if (!bridge) return;

    const section = (title) => {
      const s = document.createElement("div");
      s.className = "admin-section";
      const h = document.createElement("h2");
      h.textContent = title;
      s.appendChild(h);
      root.appendChild(s);
      return s;
    };
    const statusLine = (parent) => {
      const p = document.createElement("div");
      p.className = "admin-status";
      parent.appendChild(p);
      return p;
    };
    const flash = (elm, msg) => {
      elm.textContent = msg;
      setTimeout(() => {
        if (elm.textContent === msg) elm.textContent = "";
      }, 2500);
    };

    // ---- Space: name, contact email, member invites, photo -----------------
    const space = section("This space");
    const nameRow = document.createElement("div");
    nameRow.className = "admin-row";
    const nameLabel = document.createElement("label");
    nameLabel.textContent = "Name";
    const nameInput = document.createElement("input");
    nameInput.type = "text";
    nameInput.maxLength = 60;
    const nameSave = document.createElement("button");
    nameSave.textContent = "Save";
    nameRow.append(nameLabel, nameInput, nameSave);
    space.appendChild(nameRow);

    const emailRow = document.createElement("div");
    emailRow.className = "admin-row";
    const emailLabel = document.createElement("label");
    emailLabel.textContent = "Contact email";
    const emailInput = document.createElement("input");
    emailInput.type = "email";
    const emailSave = document.createElement("button");
    emailSave.textContent = "Save";
    emailRow.append(emailLabel, emailInput, emailSave);
    space.appendChild(emailRow);

    const invRow = document.createElement("div");
    invRow.className = "admin-row";
    const invLabel = document.createElement("label");
    invLabel.textContent = "Invites";
    // An on/off setting is a SWITCH: the label + track toggle together, and the
    // state is visible at a glance rather than encoded in button copy.
    const invWrap = document.createElement("label");
    invWrap.className = "admin-switch-label";
    const invSwitch = document.createElement("span");
    invSwitch.className = "admin-switch";
    const invCheck = document.createElement("input");
    invCheck.type = "checkbox";
    const invKnob = document.createElement("span");
    invKnob.className = "knob";
    invSwitch.append(invCheck, invKnob);
    const invText = document.createElement("span");
    invText.textContent = "Members can invite people";
    invWrap.append(invSwitch, invText);
    invRow.append(invLabel, invWrap);
    space.appendChild(invRow);

    const photoRow = document.createElement("div");
    photoRow.className = "admin-row";
    const photoLabel = document.createElement("label");
    photoLabel.textContent = "Photo";
    const photoImg = document.createElement("img");
    photoImg.className = "admin-photo";
    photoImg.alt = "";
    photoImg.style.display = "none";
    const photoPick = document.createElement("button");
    photoPick.textContent = "Upload photo";
    const photoRemove = document.createElement("button");
    photoRemove.className = "linkish danger";
    photoRemove.textContent = "Remove";
    photoRemove.style.display = "none";
    photoRow.append(photoLabel, photoImg, photoPick, photoRemove);
    space.appendChild(photoRow);
    const spaceStatus = statusLine(space);

    const paintPhoto = (has) => {
      photoImg.style.display = has ? "" : "none";
      photoRemove.style.display = has ? "" : "none";
      if (has) photoImg.src = "/api/server-avatar?t=" + Date.now();
      photoPick.textContent = has ? "Change photo" : "Upload photo";
    };

    bridge.groupInfo().then((info) => {
      if (!info) return flash(spaceStatus, "Couldn't load settings — are you an admin?");
      nameInput.value = info.name || "";
      emailInput.value = info.email || "";
      invCheck.checked = !!info.userInvites;
      paintPhoto(!!info.avatar);
      photoImg.alt = info.avatarAlt || "";
    });

    nameSave.onclick = async () => {
      const result = await bridge.setGroupName(nameInput.value.trim());
      flash(spaceStatus, result === "ok" ? "Name saved." : result === "invalid" ? "Names are 1–60 characters." : "Couldn't save — try again.");
    };
    emailSave.onclick = async () => {
      const result = await bridge.setContactEmail(emailInput.value.trim());
      flash(spaceStatus, result === "ok" ? "Contact email saved." : result === "invalid" ? "That doesn't look like an email address." : "Couldn't save — try again.");
    };
    invCheck.onchange = async () => {
      const want = invCheck.checked;
      const ok = await bridge.setUserInvites(want);
      if (ok) {
        flash(spaceStatus, want ? "Members can now invite people." : "Only admins can invite now.");
      } else {
        invCheck.checked = !want; // revert — the server didn't take it
        flash(spaceStatus, "Couldn't save — try again.");
      }
    };
    photoPick.onclick = async () => {
      if (await bridge.pickServerPhoto()) {
        paintPhoto(true);
        flash(spaceStatus, "Photo saved.");
      }
    };
    photoRemove.onclick = async () => {
      if (await bridge.removeServerPhoto()) {
        paintPhoto(false);
        flash(spaceStatus, "Photo removed.");
      } else flash(spaceStatus, "Couldn't remove the photo.");
    };

    // ---- Invite links -------------------------------------------------------
    const invites = section("Invite someone");
    const mintRow = document.createElement("div");
    mintRow.className = "admin-row";
    const mint = document.createElement("button");
    mint.textContent = "Create invite link";
    mintRow.appendChild(mint);
    invites.appendChild(mintRow);
    const linkOut = document.createElement("div");
    linkOut.className = "admin-invite-link";
    invites.appendChild(linkOut);
    const inviteStatus = statusLine(invites);
    mint.onclick = async () => {
      mint.disabled = true;
      const link = await bridge.mintInviteLink();
      mint.disabled = false;
      if (!link) return flash(inviteStatus, "Couldn't create a link — try again.");
      linkOut.textContent = link;
      try {
        await navigator.clipboard.writeText(link);
        flash(inviteStatus, "One-time link copied — send it to one person.");
      } catch {
        flash(inviteStatus, "One-time link — select it above to copy.");
      }
    };

    // ---- People -------------------------------------------------------------
    const people = section("People");
    const list = document.createElement("div");
    people.appendChild(list);
    bridge.people().then((entries) => {
      for (const p of entries || []) {
        const row = document.createElement("div");
        row.className = "admin-person";
        const who = document.createElement("span");
        who.className = "who";
        who.textContent = p.name; // user content → textContent, never innerHTML
        row.appendChild(who);
        if (p.agent) {
          const b = document.createElement("span");
          b.className = "admin-role";
          b.textContent = "BOT";
          row.appendChild(b);
        }
        if (p.role === "admin") {
          const b = document.createElement("span");
          b.className = "admin-role";
          b.textContent = "ADMIN";
          row.appendChild(b);
        }
        if (!p.joined) {
          const b = document.createElement("span");
          b.className = "admin-role";
          b.style.color = "var(--muted)";
          b.textContent = "INVITED";
          row.appendChild(b);
        }
        list.appendChild(row);
      }
    });
  },
});
