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
import { changelogParagraphs, changelogDateParts } from "../format.js";

// A release note, formatted for the read-only What's New feed: a date eyebrow
// over the cleaned prose (authorship marker dropped, hard wraps collapsed —
// changelogParagraphs). is-new tints the border for notes past the watermark.
function noteBubble(entry, isNew) {
  const b = document.createElement("div");
  b.className = "admin-bubble" + (isNew ? " is-new" : "");
  const meta = document.createElement("div");
  meta.className = "admin-bubble-meta";
  meta.textContent = formatNoteDate(entry.id) || "Update";
  const body = document.createElement("div");
  body.className = "admin-bubble-body";
  for (const para of changelogParagraphs(entry.text)) {
    const p = document.createElement("p");
    p.textContent = para; // trusted (binary-embedded), but text nodes on principle
    body.appendChild(p);
  }
  b.append(meta, body);
  return b;
}

function feedDivider(label) {
  const d = document.createElement("div");
  d.className = "admin-divider";
  const s = document.createElement("span");
  s.textContent = label;
  d.appendChild(s);
  return d;
}

// The id's date prefix (2026-07-08-…) in the viewer's locale, e.g. "Jul 8, 2026".
function formatNoteDate(id) {
  const d = changelogDateParts(id);
  if (!d) return "";
  try {
    return new Date(d.year, d.month - 1, d.day).toLocaleDateString(undefined, {
      year: "numeric",
      month: "short",
      day: "numeric",
    });
  } catch {
    return `${d.year}-${String(d.month).padStart(2, "0")}-${String(d.day).padStart(2, "0")}`;
  }
}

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
.admin-row input[type="text"], .admin-row input[type="email"], .admin-row select {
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

/* ── View switcher (Settings | What's New) + the read-only release-note feed ── */
.admin-tabs {
  display: flex; gap: 4px; padding: 4px; margin: 0 0 20px;
  background: color-mix(in srgb, var(--ink) 6%, transparent); border-radius: 12px;
}
.admin-tab {
  flex: 1 1 0; display: inline-flex; align-items: center; justify-content: center; gap: 7px;
  padding: 8px 10px; border: 0; border-radius: 9px; background: transparent;
  font: inherit; font-size: 14px; font-weight: 600; color: var(--muted); cursor: pointer;
}
.admin-tab.active {
  background: var(--panel); color: var(--ink);
  box-shadow: 0 1px 3px color-mix(in srgb, var(--ink) 12%, transparent);
}
.admin-tab:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
.admin-tab-dot {
  min-width: 18px; height: 18px; padding: 0 5px; border-radius: 999px;
  background: var(--accent); color: #fff; font-size: 11px; font-weight: 700;
  display: inline-flex; align-items: center; justify-content: center;
}

.admin-feed { display: flex; flex-direction: column; gap: 12px; }
.admin-feed-empty { color: var(--muted); font-size: 14px; text-align: center; padding: 44px 0; }
.admin-bubble {
  align-self: flex-start; max-width: 100%;
  background: var(--panel); border: 1px solid var(--border);
  border-radius: 16px; border-top-left-radius: 5px; padding: 12px 15px;
  box-shadow: 0 1px 2px color-mix(in srgb, var(--ink) 6%, transparent);
}
.admin-bubble.is-new { border-color: color-mix(in srgb, var(--accent) 55%, var(--border)); }
.admin-bubble-meta {
  font-size: 11px; font-weight: 700; letter-spacing: 0.02em; color: var(--muted); margin-bottom: 5px;
}
.admin-bubble-body p { margin: 0 0 8px; font-size: 14px; line-height: 1.5; color: var(--ink); overflow-wrap: anywhere; }
.admin-bubble-body p:last-child { margin-bottom: 0; }
.admin-divider {
  display: flex; align-items: center; gap: 10px; color: var(--muted);
  font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.09em; margin: 4px 0;
}
.admin-divider::before, .admin-divider::after { content: ""; flex: 1 1 0; height: 1px; background: var(--border); }
`,

  // Full-pane takeover. render() is sync; the data arrives via the bridge, so
  // each section draws its skeleton and fills itself in.
  render(state, el, ctx) {
    const bridge = setupBridge();
    const root = document.createElement("div");
    root.className = "admin-root";
    el.appendChild(root);
    if (!bridge) return;

    // ── Two views of this one Admin thread: Settings (default, full-screen) and
    //    What's New — the release notes, read-only (no composer, you can't post).
    //    In place of the retired Announcer, this is the admin-only home for
    //    "🚀 Just shipped": no separate feed, no second sidebar entry — the App
    //    and its "chat" are the same thread.
    const settingsPane = document.createElement("div");
    settingsPane.className = "admin-view";
    const updatesPane = document.createElement("div");
    updatesPane.className = "admin-view";
    updatesPane.hidden = true;

    const tabs = document.createElement("div");
    tabs.className = "admin-tabs";
    const mkTab = (label) => {
      const b = document.createElement("button");
      b.type = "button";
      b.className = "admin-tab";
      const t = document.createElement("span");
      t.textContent = label;
      const dot = document.createElement("span");
      dot.className = "admin-tab-dot";
      dot.hidden = true;
      b.append(t, dot);
      return { b, dot };
    };
    const settingsTab = mkTab("Settings");
    const updatesTab = mkTab("What's New");
    settingsTab.b.classList.add("active");
    tabs.append(settingsTab.b, updatesTab.b);
    root.append(tabs, settingsPane, updatesPane);

    // Seen-watermark: the id of the newest release note the admin has viewed, in
    // per-origin localStorage (each space is its own origin — no collision). The
    // tab's dot lights while unseen notes exist; opening What's New clears it.
    // (Server-side push handles the closed-app case; a cross-device sync of this
    // marker can come later.)
    const SEEN_KEY = "lchat_admin_changelog_seen";
    const getSeen = () => {
      try {
        return localStorage.getItem(SEEN_KEY) || "";
      } catch {
        return "";
      }
    };
    const setSeen = (id) => {
      try {
        localStorage.setItem(SEEN_KEY, id);
      } catch {}
    };
    let newestId = "";
    let onOpenUpdates = () => {};
    const selectTab = (which) => {
      const updates = which === "updates";
      settingsTab.b.classList.toggle("active", !updates);
      updatesTab.b.classList.toggle("active", updates);
      settingsPane.hidden = updates;
      updatesPane.hidden = !updates;
      if (updates) onOpenUpdates();
    };
    settingsTab.b.onclick = () => selectTab("settings");
    updatesTab.b.onclick = () => selectTab("updates");

    // Fill What's New from the embedded changelog (the host bridge fetches it —
    // the app holds no token of its own).
    const feed = document.createElement("div");
    feed.className = "admin-feed";
    const loading = document.createElement("div");
    loading.className = "admin-feed-empty";
    loading.textContent = "Loading…";
    feed.appendChild(loading);
    updatesPane.appendChild(feed);

    bridge.changelog().then((entries) => {
      feed.replaceChildren();
      const ordered = (Array.isArray(entries) ? entries : []).slice().reverse(); // newest first
      if (!ordered.length) {
        const empty = document.createElement("div");
        empty.className = "admin-feed-empty";
        empty.textContent = "No updates yet. New release notes will show up here.";
        feed.appendChild(empty);
        return;
      }
      newestId = ordered[0].id;
      const seenAtOpen = getSeen();
      const firstEver = !seenAtOpen;
      const seenIdx = ordered.findIndex((e) => e.id === seenAtOpen);
      // Unseen = notes newer than the watermark. A first-ever open baselines to
      // "all seen" (no backlog blast), mirroring the server-side announce.
      const unseen = firstEver ? 0 : seenIdx === -1 ? ordered.length : seenIdx;
      ordered.forEach((e, i) => {
        if (unseen > 0 && i === unseen) feed.appendChild(feedDivider("Earlier"));
        feed.appendChild(noteBubble(e, i < unseen));
      });
      const paintDot = (n) => {
        updatesTab.dot.hidden = n <= 0;
        updatesTab.dot.textContent = n > 0 ? (n > 9 ? "9+" : String(n)) : "";
      };
      paintDot(unseen);
      onOpenUpdates = () => {
        setSeen(newestId);
        paintDot(0);
      };
      if (firstEver) setSeen(newestId); // baseline silently
    });

    const section = (title) => {
      const s = document.createElement("div");
      s.className = "admin-group";
      const h = document.createElement("h2");
      h.className = "admin-eyebrow";
      h.textContent = title;
      s.appendChild(h);
      settingsPane.appendChild(s);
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
    // A setting-as-a-sentence row: text on the left, sliding switch on the
    // right. Returns the checkbox for wiring.
    const switchRow = (parent, text) => {
      const row = document.createElement("div");
      row.className = "admin-row";
      const wrap = document.createElement("label");
      wrap.className = "admin-switch-label";
      const t = document.createElement("span");
      t.className = "admin-switch-text";
      t.textContent = text;
      const sw = document.createElement("span");
      sw.className = "admin-switch";
      const check = document.createElement("input");
      check.type = "checkbox";
      const knob = document.createElement("span");
      knob.className = "knob";
      sw.append(check, knob);
      wrap.append(t, sw);
      row.appendChild(wrap);
      parent.appendChild(row);
      return check;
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
    settingsPane.appendChild(preview);
    const previewCaption = document.createElement("div");
    previewCaption.className = "admin-preview-caption";
    previewCaption.textContent = "What people see when you invite them";
    settingsPane.appendChild(previewCaption);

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
    const invCheck = switchRow(perms, "Members can invite people");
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

    // ---- Updates ---------------------------------------------------------------
    const updSec = section("Updates");
    const updDesc = document.createElement("p");
    updDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
    updDesc.textContent =
      "The server can keep itself up to date. Stable is well tested; Beta gets features a little earlier; Edge is the bleeding edge. Updates install in seconds and never touch your data.";
    updSec.appendChild(updDesc);
    const updInfo = document.createElement("p");
    updInfo.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
    updSec.appendChild(updInfo);
    const autoCheck = switchRow(updSec, "Install updates automatically");
    const dlCheck = switchRow(updSec, "Download new versions automatically");
    const chanRow = document.createElement("div");
    chanRow.className = "admin-row";
    const chanLabel = document.createElement("label");
    chanLabel.textContent = "Channel";
    const chanSelect = document.createElement("select");
    for (const [value, text] of [
      ["stable", "Stable — well tested (recommended)"],
      ["beta", "Beta — near-stable"],
      ["edge", "Edge — the bleeding edge"],
    ]) {
      const o = document.createElement("option");
      o.value = value;
      o.textContent = text;
      chanSelect.appendChild(o);
    }
    chanRow.append(chanLabel, chanSelect);
    updSec.appendChild(chanRow);
    const updStatus = statusLine(updSec);

    const paintUpdateInfo = (update, channel, pin) => {
      const u = update || {};
      let line = `Running build ${u.build || "unknown"}`;
      if (pin) {
        line += ` — pinned to ${pin}; automatic updates are paused (pick a channel to resume)`;
      } else if (u.available_version && u.available_version !== u.build) {
        line += ` — ${u.available_version} is available on ${channel}`;
      } else if (u.checked_at) {
        line += ` — up to date on ${channel}`;
      } else {
        line += " — hasn't checked for updates yet";
      }
      updInfo.textContent = line + ".";
    };

    // A pin shows as an extra selected option in the channel picker; choosing
    // a real channel clears it (one combined write) and the option disappears.
    const PINNED = "__pinned__";
    let pinnedOpt = null;
    const showPinned = (pin) => {
      if (pinnedOpt) {
        pinnedOpt.remove();
        pinnedOpt = null;
      }
      if (pin) {
        pinnedOpt = document.createElement("option");
        pinnedOpt.value = PINNED;
        pinnedOpt.textContent = `Pinned to ${pin}`;
        chanSelect.appendChild(pinnedOpt);
        chanSelect.value = PINNED;
      }
    };

    const updState = { update: {}, channel: "stable", pin: "" };
    const saveUpdatePref = async (patch, revert, saved) => {
      if (await bridge.setUpdatePrefs(patch)) {
        flash(updStatus, saved);
        return true;
      }
      revert();
      flash(updStatus, "Couldn't save — try again.");
      return false;
    };
    autoCheck.onchange = () =>
      saveUpdatePref(
        { update_auto: autoCheck.checked },
        () => (autoCheck.checked = !autoCheck.checked),
        autoCheck.checked ? "Updates will install automatically." : "Updates won't install until you choose to.",
      );
    dlCheck.onchange = () =>
      saveUpdatePref(
        { update_download: dlCheck.checked },
        () => (dlCheck.checked = !dlCheck.checked),
        dlCheck.checked ? "New versions will download automatically." : "New versions won't download automatically.",
      );
    chanSelect.onchange = async () => {
      if (chanSelect.value === PINNED) return; // pinning happens via deploy tooling, not here
      const prev = updState.channel;
      const revert = () => (chanSelect.value = pinnedOpt ? PINNED : prev);
      // Picking a channel also clears any pin — that's how updates resume.
      const ok = await saveUpdatePref(
        { update_channel: chanSelect.value, update_pin: "" },
        revert,
        `Now on the ${chanSelect.value} channel.`,
      );
      if (ok) {
        updState.channel = chanSelect.value;
        updState.pin = "";
        showPinned("");
        paintUpdateInfo(updState.update, updState.channel, "");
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
      autoCheck.checked = !!info.updateAuto;
      dlCheck.checked = !!info.updateDownload;
      updState.channel = info.updateChannel || "stable";
      updState.update = info.update || {};
      updState.pin = info.updatePin || "";
      chanSelect.value = updState.channel;
      showPinned(updState.pin);
      paintUpdateInfo(updState.update, updState.channel, updState.pin);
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
    const delegateDesc = document.createElement("p");
    delegateDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
    delegateDesc.textContent = "Create a link someone can use to join as admin, or to claim admin role on their existing account.";
    delegateSec.appendChild(delegateDesc);
    const delegateRow = document.createElement("div");
    delegateRow.className = "admin-row admin-row-end";
    const delegateBtn = document.createElement("button");
    delegateBtn.textContent = "Create admin invite";
    delegateRow.appendChild(delegateBtn);
    delegateSec.appendChild(delegateRow);
    const delegateStatus = statusLine(delegateSec);

    delegateBtn.onclick = async () => {
      delegateBtn.disabled = true;
      flash(delegateStatus, "Creating invite…");
      const result = await bridge.createAdminInvite();
      delegateBtn.disabled = false;
      if (!result) {
        flash(delegateStatus, "Couldn't create invite — try again.");
        return;
      }
      flash(delegateStatus, "");
      showInviteModal(result.link, "Admin invite");
    };

    // Modal for displaying invite link (QR + link, same as the web admin console)
    const showInviteModal = (link, title) => {
      const { qrCanvas } = ctx.imports || {};
      const backdrop = document.createElement("div");
      backdrop.style.cssText = "position:fixed;inset:0;background:rgba(0,0,0,0.5);display:flex;align-items:center;justify-content:center;z-index:9999";
      const card = document.createElement("div");
      card.style.cssText = "background:var(--panel);border-radius:12px;padding:24px;max-width:320px;box-shadow:0 10px 40px rgba(0,0,0,0.3)";
      const h = document.createElement("h3");
      h.textContent = title || "Admin invite";
      h.style.cssText = "margin:0 0 12px;font-size:18px;font-weight:700";
      card.appendChild(h);
      if (qrCanvas) {
        const qrDiv = document.createElement("div");
        qrDiv.style.cssText = "text-align:center;margin:16px 0";
        try {
          qrDiv.appendChild(qrCanvas(link, { scale: 6, margin: 4 }));
        } catch {
          qrDiv.textContent = "Link too long for QR";
        }
        card.appendChild(qrDiv);
      }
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

    // Deliberately NOT here: inviting people (part of the main chat experience —
    // the + menu) and the member list (people show up in New chat). The panel is
    // for what ONLY an admin can touch.
  },
});
