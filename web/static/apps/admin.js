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
.admin-root { max-width: 480px; margin: 0 auto; padding: 28px 20px 48px; }

/* The one card on this page: a live miniature of the invitation card — the
   actual surface these settings control (branding renders where no key exists
   yet). Editing below updates it as you type. */
.admin-preview {
  display: flex; flex-direction: column; align-items: center; text-align: center;
  padding: 28px 22px 24px; border-radius: 22px;
  background: var(--panel);
  border: 1px solid color-mix(in srgb, var(--ink) 8%, transparent);
  box-shadow: 0 10px 34px color-mix(in srgb, var(--ink) 10%, transparent);
}
.admin-preview-photo {
  width: 64px; height: 64px; border-radius: 16px; object-fit: cover; margin-bottom: 12px;
}
.admin-preview-glyph { font-size: 44px; line-height: 64px; margin-bottom: 12px; }
.admin-preview-title { font-size: 18px; font-weight: 700; color: var(--ink); overflow-wrap: anywhere; }
.admin-preview-sub { font-size: 13px; color: var(--muted); margin-top: 4px; }
.admin-preview-caption {
  text-align: center; font-size: 12px; color: var(--muted); margin: 10px 0 6px;
}

/* Sections sit unboxed on the page: a small-caps eyebrow over a hairline —
   quiet structure, so the preview card stays the one loud thing. */
.admin-group { border-top: 1px solid var(--border); margin-top: 26px; padding-top: 16px; }
.admin-eyebrow {
  font-size: 11px; font-weight: 700; letter-spacing: 0.09em; text-transform: uppercase;
  color: var(--muted); margin: 0 0 12px;
}
.admin-row { display: flex; gap: 10px; align-items: center; margin: 10px 0; flex-wrap: wrap; }
.admin-row label { flex: 0 0 104px; font-size: 14px; color: var(--muted); }
.admin-row input[type="text"], .admin-row input[type="email"] {
  flex: 1 1 160px; min-width: 0; font: inherit; padding: 8px 12px;
  border: 1px solid var(--border); border-radius: 10px; background: transparent; color: var(--ink);
}
.admin-row input:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; border-color: transparent; }
.admin-row button { flex: none; }
.admin-status { font-size: 13px; color: var(--muted); min-height: 1.2em; }
.admin-photo { width: 56px; height: 56px; border-radius: 12px; object-fit: cover; border: 1px solid var(--border); }
.admin-row-end { justify-content: flex-end; }
/* More specific than the generic .admin-row label column rule above — the
   switch's label IS the whole row (sentence left, switch right). */
.admin-row .admin-switch-label { display: flex; align-items: center; gap: 10px; cursor: pointer; font-size: 14px; flex: 1 1 auto; min-width: 0; }
.admin-switch-text { flex: 1 1 auto; }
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
      s.className = "admin-group";
      const h = document.createElement("h2");
      h.className = "admin-eyebrow";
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

    // ---- The invitation preview: what these settings actually control -------
    // A live miniature of the join card (the one keyless surface): the photo and
    // name here are exactly what an invited person sees, so edits below show
    // their effect the moment you type.
    const preview = document.createElement("div");
    preview.className = "admin-preview";
    const previewGlyph = document.createElement("div");
    previewGlyph.className = "admin-preview-glyph";
    previewGlyph.textContent = "💬";
    const previewPhoto = document.createElement("img");
    previewPhoto.className = "admin-preview-photo";
    previewPhoto.alt = "";
    previewPhoto.style.display = "none";
    const previewTitle = document.createElement("div");
    previewTitle.className = "admin-preview-title";
    const previewSub = document.createElement("div");
    previewSub.className = "admin-preview-sub";
    previewSub.textContent = "Private, end-to-end encrypted chat.";
    preview.append(previewGlyph, previewPhoto, previewTitle, previewSub);
    root.appendChild(preview);
    const previewCaption = document.createElement("div");
    previewCaption.className = "admin-preview-caption";
    previewCaption.textContent = "What people see when you invite them";
    root.appendChild(previewCaption);

    const paintPreview = (name, hasPhoto, alt) => {
      previewTitle.textContent = "You're invited to " + (name || "your space");
      previewGlyph.style.display = hasPhoto ? "none" : "";
      previewPhoto.style.display = hasPhoto ? "" : "none";
      if (hasPhoto) {
        previewPhoto.src = "/api/server-avatar?t=" + Date.now();
        previewPhoto.alt = alt || "";
      }
    };

    // ---- This space: name + contact, saved together -------------------------
    const space = section("This space");
    const nameRow = document.createElement("div");
    nameRow.className = "admin-row";
    const nameLabel = document.createElement("label");
    nameLabel.textContent = "Name";
    const nameInput = document.createElement("input");
    nameInput.type = "text";
    nameInput.maxLength = 60;
    nameRow.append(nameLabel, nameInput);
    space.appendChild(nameRow);
    const photoState = { has: false, alt: "" };
    nameInput.addEventListener("input", () => paintPreview(nameInput.value.trim(), photoState.has, photoState.alt));

    const emailRow = document.createElement("div");
    emailRow.className = "admin-row";
    const emailLabel = document.createElement("label");
    emailLabel.textContent = "Contact email";
    const emailInput = document.createElement("input");
    emailInput.type = "email";
    emailRow.append(emailLabel, emailInput);
    space.appendChild(emailRow);

    const saveRow = document.createElement("div");
    saveRow.className = "admin-row admin-row-end";
    const save = document.createElement("button");
    save.textContent = "Save";
    saveRow.appendChild(save);
    space.appendChild(saveRow);
    const spaceStatus = statusLine(space);

    save.onclick = async () => {
      const result = await bridge.saveSpace({ name: nameInput.value.trim(), email: emailInput.value.trim() });
      flash(
        spaceStatus,
        result === "ok"
          ? "Saved."
          : result === "invalid"
            ? "That didn't save — names are 1–60 characters, and the email has to look like one."
            : "Couldn't save — try again.",
      );
    };

    // ---- Permissions ---------------------------------------------------------
    const perms = section("Permissions");
    const invRow = document.createElement("div");
    invRow.className = "admin-row";
    // The setting IS the sentence: text on the left, switch on the right.
    const invWrap = document.createElement("label");
    invWrap.className = "admin-switch-label";
    const invText = document.createElement("span");
    invText.className = "admin-switch-text";
    invText.textContent = "Members can invite people";
    const invSwitch = document.createElement("span");
    invSwitch.className = "admin-switch";
    const invCheck = document.createElement("input");
    invCheck.type = "checkbox";
    const invKnob = document.createElement("span");
    invKnob.className = "knob";
    invSwitch.append(invCheck, invKnob);
    invWrap.append(invText, invSwitch);
    invRow.appendChild(invWrap);
    perms.appendChild(invRow);
    const permsStatus = statusLine(perms);

    invCheck.onchange = async () => {
      const want = invCheck.checked;
      const ok = await bridge.setUserInvites(want);
      if (ok) {
        flash(permsStatus, want ? "Members can now invite people." : "Only admins can invite now.");
      } else {
        invCheck.checked = !want; // revert — the server didn't take it
        flash(permsStatus, "Couldn't save — try again.");
      }
    };

    // ---- Photo ----------------------------------------------------------------
    const photoSec = section("Photo");
    const photoRow = document.createElement("div");
    photoRow.className = "admin-row";
    const photoImg = document.createElement("img");
    photoImg.className = "admin-photo";
    photoImg.alt = "";
    photoImg.style.display = "none";
    const photoPick = document.createElement("button");
    photoPick.textContent = "Upload";
    const photoRemove = document.createElement("button");
    photoRemove.className = "linkish danger";
    photoRemove.textContent = "Remove";
    photoRemove.style.display = "none";
    photoRow.append(photoImg, photoPick, photoRemove);
    photoSec.appendChild(photoRow);
    // Alt text lives with the photo (and would otherwise be silently reset by a
    // photo change) — editable here without re-uploading the image.
    const altRow = document.createElement("div");
    altRow.className = "admin-row";
    altRow.style.display = "none";
    const altLabel = document.createElement("label");
    altLabel.textContent = "Alt text";
    const altInput = document.createElement("input");
    altInput.type = "text";
    altInput.maxLength = 300;
    altInput.placeholder = "Describe the photo";
    const altSave = document.createElement("button");
    altSave.textContent = "Save";
    altRow.append(altLabel, altInput, altSave);
    photoSec.appendChild(altRow);
    const photoStatus = statusLine(photoSec);
    altSave.onclick = async () => {
      const ok = await bridge.setAvatarAlt(altInput.value.trim());
      if (ok) {
        photoState.alt = altInput.value.trim();
        photoImg.alt = photoState.alt;
        paintPreview(nameInput.value.trim(), photoState.has, photoState.alt);
        flash(photoStatus, "Alt text saved.");
      } else flash(photoStatus, "Couldn't save — try again.");
    };

    const paintPhoto = (has) => {
      photoState.has = has;
      photoImg.style.display = has ? "" : "none";
      photoRemove.style.display = has ? "" : "none";
      altRow.style.display = has ? "" : "none"; // alt text only means something with a photo
      if (has) photoImg.src = "/api/server-avatar?t=" + Date.now();
      photoPick.textContent = has ? "Change" : "Upload";
      paintPreview(nameInput.value.trim(), has, photoState.alt);
    };

    bridge.groupInfo().then((info) => {
      if (!info) return flash(spaceStatus, "Couldn't load settings — are you an admin?");
      nameInput.value = info.name || "";
      emailInput.value = info.email || "";
      invCheck.checked = !!info.userInvites;
      photoState.alt = info.avatarAlt || "";
      photoImg.alt = photoState.alt;
      altInput.value = photoState.alt;
      paintPhoto(!!info.avatar);
    });

    photoPick.onclick = async () => {
      // Pass the current alt text with the upload — the server resets alt on
      // every photo change, and a swap shouldn't silently drop the description.
      if (await bridge.pickServerPhoto(altInput.value.trim())) {
        photoState.alt = altInput.value.trim();
        paintPhoto(true);
        flash(photoStatus, "Photo saved.");
      }
    };
    photoRemove.onclick = async () => {
      if (await bridge.removeServerPhoto()) {
        paintPhoto(false);
        flash(photoStatus, "Photo removed.");
      } else flash(photoStatus, "Couldn't remove the photo.");
    };

    // ---- Delegate admin role -------------------------------------------------
    const delegateSec = section("Delegate admin role");
    const delegateRow = document.createElement("div");
    delegateRow.className = "admin-row";
    const selectLabel = document.createElement("label");
    selectLabel.textContent = "Member";
    const userSelect = document.createElement("select");
    userSelect.style.flex = "1 1 160px";
    userSelect.style.minWidth = "0";
    userSelect.style.font = "inherit";
    userSelect.style.padding = "8px 12px";
    userSelect.style.border = "1px solid var(--border)";
    userSelect.style.borderRadius = "10px";
    userSelect.style.background = "transparent";
    userSelect.style.color = "var(--ink)";
    const delegateBtn = document.createElement("button");
    delegateBtn.textContent = "Create admin invite";
    delegateRow.append(selectLabel, userSelect, delegateBtn);
    delegateSec.appendChild(delegateRow);
    const delegateStatus = statusLine(delegateSec);

    const refreshUsers = async () => {
      const users = await bridge.listUsers();
      if (!users) {
        flash(delegateStatus, "Couldn't load members — try again.");
        return;
      }
      userSelect.replaceChildren();
      const noneOpt = document.createElement("option");
      noneOpt.value = "";
      noneOpt.textContent = "Select a member…";
      userSelect.appendChild(noneOpt);
      for (const u of users.users || []) {
        if (u.devices > 0 && u.role !== "admin") {
          const opt = document.createElement("option");
          opt.value = u.id;
          opt.textContent = u.label || `Member (${u.devices} device${u.devices === 1 ? "" : "s"})`;
          userSelect.appendChild(opt);
        }
      }
      if (userSelect.children.length === 1) {
        noneOpt.textContent = "No members to promote";
        delegateBtn.disabled = true;
      } else {
        delegateBtn.disabled = false;
      }
    };

    delegateBtn.onclick = async () => {
      const userId = userSelect.value.trim();
      if (!userId) {
        flash(delegateStatus, "Pick a member first.");
        return;
      }
      delegateBtn.disabled = true;
      flash(delegateStatus, "Creating invite…");
      const result = await bridge.createAdminInvite(userId, "");
      if (!result) {
        flash(delegateStatus, "Couldn't create invite — try again.");
        delegateBtn.disabled = false;
        return;
      }
      flash(delegateStatus, "");
      delegateBtn.disabled = false;
      showInviteModal(result.link, "Admin invite");
    };

    // Modal for displaying invite link (QR + link, same as the web admin console)
    const showInviteModal = (link, title) => {
      const { qrCanvas } = ctx.imports || {};
      if (!qrCanvas) {
        flash(delegateStatus, "QR unavailable — copy the link instead:");
        const linkDiv = document.createElement("div");
        linkDiv.style.cssText = "margin-top:10px;padding:12px;background:var(--panel);border-radius:8px;font-size:12px;word-break:break-all;font-family:monospace;color:var(--muted)";
        linkDiv.textContent = link;
        delegateSec.appendChild(linkDiv);
        return;
      }
      const backdrop = document.createElement("div");
      backdrop.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,0.5);display:flex;align-items:center;justify-content:center;z-index:9999";
      const card = document.createElement("div");
      card.style.cssText = "background:var(--panel);border-radius:12px;padding:24px;max-width:320px;box-shadow:0 10px 40px rgba(0,0,0,0.3)";
      const h = document.createElement("h3");
      h.textContent = title || "Admin invite";
      h.style.cssText = "margin:0 0 12px;font-size:18px;font-weight:700";
      card.appendChild(h);
      const qrDiv = document.createElement("div");
      qrDiv.style.cssText = "text-align:center;margin:16px 0";
      try {
        qrDiv.appendChild(qrCanvas(link, { scale: 6, margin: 4 }));
      } catch {
        qrDiv.textContent = "Link too long for QR";
      }
      card.appendChild(qrDiv);
      const linkBox = document.createElement("div");
      linkBox.style.cssText = "background:color-mix(in srgb,var(--ink) 5%,transparent);border-radius:8px;padding:12px;font-size:11px;font-family:monospace;word-break:break-all;color:var(--muted);margin:12px 0;cursor:pointer";
      linkBox.textContent = link;
      linkBox.title = "Tap to select";
      linkBox.onclick = () => {
        const range = document.createRange();
        range.selectNodeContents(linkBox);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(range);
      };
      card.appendChild(linkBox);
      const btnRow = document.createElement("div");
      btnRow.style.cssText = "display:flex;gap:8px;margin-top:16px";
      const copyBtn = document.createElement("button");
      copyBtn.textContent = "Copy";
      copyBtn.onclick = async () => {
        try {
          await navigator.clipboard.writeText(link);
          copyBtn.textContent = "Copied ✓";
          setTimeout(() => (copyBtn.textContent = "Copy"), 2000);
        } catch {
          copyBtn.textContent = "Select above to copy";
        }
      };
      const closeBtn = document.createElement("button");
      closeBtn.className = "secondary";
      closeBtn.textContent = "Done";
      closeBtn.onclick = () => backdrop.remove();
      btnRow.append(copyBtn, closeBtn);
      card.appendChild(btnRow);
      backdrop.appendChild(card);
      document.body.appendChild(backdrop);
      backdrop.addEventListener("click", (e) => {
        if (e.target === backdrop) backdrop.remove();
      });
    };

    refreshUsers();

    // Deliberately NOT here: inviting people (part of the main chat experience —
    // the + menu) and the member list (people show up in New chat). The panel is
    // for what ONLY an admin can touch.
  },
});
