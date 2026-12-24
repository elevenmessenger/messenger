// 🤖 The Admin app's interface — the full-pane settings panel, split out of
// apps/admin.js so the chat page doesn't download and parse it at boot. Only
// admins ever open it; apps/admin.js (the registration: events, /admin,
// chatMessage) stays eager and loads this through lazyRender in apps.js.
//
// Like the setup conversation (and unlike ordinary mini-apps), this is a
// HOST-OWNED surface: instance settings are real server state, not thread
// events, so everything reads and writes through the host bridge
// (setSetupBridge in shell.js) — the app itself holds no tokens and no fetch
// calls of its own. The one thing that DOES live in the thread's event log is
// the update stream: release notes the app posts (admin.note), read in the
// companion Chat view — see announceNew below.
import { namespace, setupBridge } from "./apps.js";
import { changelogParagraphs } from "./format.js";
import { joinLinksSection } from "./adminpanel-joinlinks.js";
import { levelsSection } from "./adminpanel-levels.js";
import { reportsSection } from "./adminpanel-reports.js";

const N = namespace("admin");

// A textarea that tracks its content height (the composer's behaviour): no
// inner scrollbar, the field is as tall as what's written. Returns the fit
// function so callers can re-run it after setting .value programmatically —
// an input event only fires for typing.
function fitHeight(ta) {
  const fit = () => {
    ta.style.height = "auto";
    ta.style.height = ta.scrollHeight + 2 + "px"; // +2: the two 1px borders (border-box)
  };
  ta.style.resize = "none";
  ta.style.overflow = "hidden";
  ta.addEventListener("input", fit);
  // A width change re-wraps the text (rows stack on narrow panes, panes
  // resize), so re-fit on any size change; the initial observe callback also
  // covers first layout. Settles immediately: re-applying the same height
  // stops the observer cascade.
  if (typeof ResizeObserver !== "undefined") new ResizeObserver(fit).observe(ta);
  else requestAnimationFrame(fit);
  return fit;
}

// ── Release notes → the Chat view ─────────────────────────────────────────
// In place of the retired Announcer bot, the Admin app POSTS each new release
// note into this thread as an ordinary encrypted event; chatMessage projects it
// as a bubble from "Admin", so updates read as a conversation — the same
// one-log-two-views model as To-do, with the chat side read-only (chatReadOnly).
// State is just the ids already posted; the first-ever run baselines silently
// (records everything current, posts nothing) so a new admin isn't greeted by
// the whole backlog — exactly the Announcer's first-tick behaviour.
//
// Runs once per thread per page load, when the app renders. The check needs
// state AFTER the history fold, which is exactly when render() first fires.
//
// An emit on a closed socket returns false — and right after a reload the
// Admin thread often renders BEFORE the WebSocket is up (it reopens as the
// active thread during boot). An idle thread may never render again (no events
// arrive to trigger one), so a failed send can't wait for the next render: it
// retries here, briefly, re-reading state each attempt. `posted` guards the
// same pass re-sending an entry whose echo hasn't folded back yet.
const announcedFor = new Set();
async function announceNew(ctx) {
  if (announcedFor.has(ctx.threadId)) return;
  announcedFor.add(ctx.threadId);
  try {
    const bridge = setupBridge();
    if (!bridge || !bridge.changelog) return;
    const entries = await bridge.changelog(); // oldest-first, [] on failure
    if (!entries.length) return;
    const posted = new Set();
    for (let attempt = 0; attempt < 15; attempt++) {
      if (attempt) await new Promise((r) => setTimeout(r, 2000));
      // getState() is undefined until the thread's FIRST event folds — and on a
      // brand-new Admin thread the baseline we're about to post IS that first
      // event, so guard the empty store.
      const seen = new Set((ctx.getState() || {}).seen || []);
      let unsent = false;
      if (!seen.size && !posted.size) {
        // First run: baseline silently — record everything current, post nothing.
        if (await ctx.emit({ type: "admin.baseline", ids: entries.map((e) => e.id) })) return;
        unsent = true;
      } else {
        for (const e of entries) {
          if (!e.id || seen.has(e.id) || posted.has(e.id)) continue;
          const text = changelogParagraphs(e.text).join("\n\n");
          if (!text) continue;
          if (await ctx.emit({ type: "admin.note", id: e.id, text })) posted.add(e.id);
          else {
            unsent = true;
            break;
          }
        }
      }
      if (!unsent) return;
    }
    announcedFor.delete(ctx.threadId); // still unsent after ~30s — a later render retries
  } catch {
    announcedFor.delete(ctx.threadId);
  }
}

export const styles = `
/* width:100% — as a flex item with auto margins the root SHRINK-TO-FITS, so
   one unshrinkable row used to size the whole page past the pane and the
   admin panel side-scrolled on phones. Also the container the row rules
   below query against. */
.admin-root {
  max-width: 480px; width: 100%; margin: 0 auto; padding: 28px 20px 48px;
  container-type: inline-size;
}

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
/* mirrors .welcome-desc on the real join card: the description is content to
   read, not chrome — a tinted panel with full-strength text. */
.admin-preview-desc {
  font-size: 12px; color: var(--ink); text-align: left;
  background: color-mix(in srgb, var(--accent) 8%, transparent);
  border-radius: 10px; padding: 8px 10px; margin-top: 8px;
  white-space: pre-wrap; overflow-wrap: anywhere;
}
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
.admin-row input[type="text"], .admin-row input[type="email"], .admin-row select, .admin-row textarea {
  flex: 1 1 160px; min-width: 0; font: inherit; padding: 8px 12px;
  border: 1px solid var(--border); border-radius: 10px; background: transparent; color: var(--ink);
}
/* Textareas autogrow (the fitHeight helper owns the height); the floor keeps
   an empty field inviting. lh needs a current browser — without it the floor
   is just absent and autogrow still works. */
.admin-row textarea { resize: none; overflow: hidden; min-height: calc(3lh + 18px); }
.admin-row-top { align-items: flex-start; } /* textarea rows: label hugs the top */
.admin-row-top label { padding-top: 8px; }
/* Narrow pane (phones, the Mac's split sidebar): the label column doesn't fit
   beside its field — stack each row instead. The switch rows are untouched
   (their label IS the row; the more-specific rule below keeps them one line).
   The query measures the root's CONTENT box (its 40px padding excluded), so
   the full 480px root reads as 440 — 420 keeps desktop side-by-side. */
@container (max-width: 420px) {
  .admin-row label { flex: 1 1 100%; }
  .admin-row-top label { padding-top: 0; }
}
.admin-row input:focus-visible, .admin-row textarea:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; border-color: transparent; }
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
`;

// Full-pane takeover. render() is sync; the data arrives via the bridge, so
// each section draws its skeleton and fills itself in.
export function render(state, el, ctx) {
  const bridge = setupBridge();
  const root = document.createElement("div");
  root.className = N.cls("root");
  el.appendChild(root);
  if (!bridge) return;

  // Post any release notes that shipped since the last visit into the Chat
  // view (this thread's read-only stream) — see announceNew below.
  announceNew(ctx);

  const section = (title) => {
    const s = document.createElement("div");
    s.className = N.cls("group");
    const h = document.createElement("h2");
    h.className = N.cls("eyebrow");
    h.textContent = title;
    s.appendChild(h);
    root.appendChild(s);
    return s;
  };
  const statusLine = (parent) => {
    const p = document.createElement("div");
    p.className = N.cls("status");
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
    row.className = N.cls("row");
    const wrap = document.createElement("label");
    wrap.className = N.cls("switch-label");
    const t = document.createElement("span");
    t.className = N.cls("switch-text");
    t.textContent = text;
    const sw = document.createElement("span");
    sw.className = N.cls("switch");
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

  // The shared kit the split-out sections (adminpanel-*.js) draw with.
  const kit = { bridge, N, section, statusLine, flash, fitHeight };

  // ---- The invitation preview: what these settings actually control -------
  // A live miniature of the join card (the one keyless surface): the photo and
  // name here are exactly what an invited person sees, so edits below show
  // their effect the moment you type.
  const preview = document.createElement("div");
  preview.className = N.cls("preview");
  const previewGlyph = document.createElement("div");
  previewGlyph.className = N.cls("preview-glyph");
  previewGlyph.textContent = "💬";
  const previewPhoto = document.createElement("img");
  previewPhoto.className = N.cls("preview-photo");
  previewPhoto.alt = "";
  previewPhoto.style.display = "none";
  const previewTitle = document.createElement("div");
  previewTitle.className = N.cls("preview-title");
  const previewSub = document.createElement("div");
  previewSub.className = N.cls("preview-sub");
  previewSub.textContent = "Private, end-to-end encrypted chat.";
  // The space description renders on the real join card (below the sub line),
  // so the miniature mirrors it — live as the admin types, hidden when empty.
  const previewDesc = document.createElement("div");
  previewDesc.className = "admin-preview-desc";
  previewDesc.style.display = "none";
  preview.append(previewGlyph, previewPhoto, previewTitle, previewSub, previewDesc);
  root.appendChild(preview);
  const previewCaption = document.createElement("div");
  previewCaption.className = N.cls("preview-caption");
  previewCaption.textContent = "What people see when you invite them";
  root.appendChild(previewCaption);

  const paintPreview = (name, hasPhoto, alt) => {
    previewTitle.textContent = "You're invited to " + (name || "your space");
    previewGlyph.style.display = hasPhoto ? "none" : "";
    previewPhoto.style.display = hasPhoto ? "" : "none";
    if (hasPhoto) {
      // Via the bridge: while sealed the raw endpoint serves ciphertext,
      // and the shell hands back a decrypted object URL instead.
      bridge.serverAvatarURL().then((url) => {
        if (url) previewPhoto.src = url;
        else {
          previewGlyph.style.display = "";
          previewPhoto.style.display = "none";
        }
      });
      previewPhoto.alt = alt || "";
    }
  };

  // ---- This space: name + contact, saved together -------------------------
  const space = section("This space");
  const nameRow = document.createElement("div");
  nameRow.className = N.cls("row");
  const nameLabel = document.createElement("label");
  nameLabel.textContent = "Name";
  const nameInput = document.createElement("input");
  nameInput.type = "text";
  nameInput.maxLength = 60;
  nameRow.append(nameLabel, nameInput);
  space.appendChild(nameRow);
  const photoState = { has: false, alt: "" };
  nameInput.addEventListener("input", () => paintPreview(nameInput.value.trim(), photoState.has, photoState.alt));

  const descRow = document.createElement("div");
  descRow.className = "admin-row admin-row-top";
  const descLabel = document.createElement("label");
  descLabel.textContent = "Description";
  const descInput = document.createElement("textarea");
  descInput.rows = 3;
  descInput.maxLength = 500;
  descInput.placeholder = "What is this space? Members and the people they invite can read this.";
  const descFit = fitHeight(descInput);
  descRow.append(descLabel, descInput);
  space.appendChild(descRow);
  const paintPreviewDesc = () => {
    const d = descInput.value.trim();
    previewDesc.textContent = d;
    previewDesc.style.display = d ? "" : "none";
  };
  descInput.addEventListener("input", paintPreviewDesc);

  const emailRow = document.createElement("div");
  emailRow.className = N.cls("row");
  const emailLabel = document.createElement("label");
  emailLabel.textContent = "Contact email";
  const emailInput = document.createElement("input");
  emailInput.type = "email";
  emailRow.append(emailLabel, emailInput);
  space.appendChild(emailRow);

  const saveRow = document.createElement("div");
  saveRow.className = `${N.cls("row")} ${N.cls("row-end")}`;
  const save = document.createElement("button");
  save.textContent = "Save";
  saveRow.appendChild(save);
  space.appendChild(saveRow);
  const spaceStatus = statusLine(space);

  save.onclick = async () => {
    const result = await bridge.saveSpace({
      name: nameInput.value.trim(),
      email: emailInput.value.trim(),
      description: descInput.value.trim(),
    });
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

  joinLinksSection(kit);

  // ---- Privacy: sealed branding (docs/no-plaintext.md) ------------------------
  // One switch: lock the space's name, description, photo, and admin contact
  // into a sealed blob only link-holders can open. The shell does all crypto;
  // this is pure UI over bridge.brandingSeal/brandingUnseal.
  const sealSec = section("Privacy");
  const sealDesc = document.createElement("p");
  sealDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  sealDesc.textContent =
    "Normally the space's name, photo, and description sit on the server so invite pages can show them. " +
    // 🤖 Only a space Eleven hosts tells the cloud its name (spacestats.go,
    // the same flag); on anyone else's server this would be untrue.
    (window.__entitlement
      ? "Eleven's team can also see the name in their list of spaces, unless it's sealed. "
      : "") +
    "Sealing locks them in a box only your invite links can open — the people who run the server are never sent a key. " +
    "Messages and photos people share are always locked, either way.";
  sealSec.appendChild(sealDesc);
  const sealCheck = switchRow(sealSec, "Seal the space's name and photo");
  const sealStatus = statusLine(sealSec);
  sealCheck.disabled = true;
  bridge.brandingSealed().then((sealed) => {
    sealCheck.checked = sealed;
    sealCheck.disabled = false;
  });
  sealCheck.onchange = async () => {
    const want = sealCheck.checked;
    sealCheck.disabled = true;
    const r = want ? await bridge.brandingSeal() : await bridge.brandingUnseal();
    sealCheck.disabled = false;
    if (r === "ok") {
      flash(
        sealStatus,
        want
          ? "Sealed. New invite links carry the key; the server holds only the locked box."
          : "Unsealed. The name and description are readable on the server again — re-add the photo if you had one.",
      );
    } else {
      sealCheck.checked = !want; // revert — the server didn't take it
      flash(sealStatus, "Couldn't change the seal — try again.");
    }
  };

  // ---- Features --------------------------------------------------------------
  // The per-instance gates (default on). Each switch is one partial write;
  // the server enforces the gate — these entry points just follow suit on
  // members' next load.
  const featSec = section("Features");
  const featDesc = document.createElement("p");
  featDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  featDesc.textContent =
    "Switch off the parts of the app your space doesn't want. Existing chats keep working either way — turning something off just stops new use.";
  featSec.appendChild(featDesc);
  const featRow = (label, key, onMsg, offMsg) => {
    const check = switchRow(featSec, label);
    check.onchange = async () => {
      const want = check.checked;
      if (await bridge.setFeatures({ [key]: want })) {
        flash(featStatus, want ? onMsg : offMsg);
      } else {
        check.checked = !want; // revert — the server didn't take it
        flash(featStatus, "Couldn't save — try again.");
      }
    };
    return check;
  };
  const aiCheck = featRow(
    "Enable AI",
    "ai_enabled",
    "AI replies are on.",
    "AI replies are off — helpers answer commands only.",
  );
  const botsCheck = featRow(
    "Enable bots",
    "bots_enabled",
    "Members can create bots again.",
    "Bot creation is off — existing bots keep running.",
  );
  const appsCheck = featRow(
    "Enable apps",
    "apps_enabled",
    "Apps are back in the New-chat menu.",
    "Apps are off — existing app chats keep working.",
  );
  const memberAppsCheck = featRow(
    "Let members make their own apps",
    "member_apps_enabled",
    "Members can make their own apps again.",
    "Member-made apps are off — apps already deployed keep working.",
  );
  // Inverted semantics on purpose: ON = restricted. The registry is E2EE
  // fold state, so this is client-honored policy, not a server wall — the
  // sheet, @everyone, and read-time filtering all respect it.
  const spaceCheck = featRow(
    "Space-wide apps: admins only",
    "space_installs_admins",
    "Only admins can add apps for everyone now.",
    "Anyone can add apps for everyone again.",
  );
  const featStatus = statusLine(featSec);

  levelsSection(kit);

  reportsSection(kit);

  // ---- Updates ---------------------------------------------------------------
  const updSec = section("Updates");
  const updDesc = document.createElement("p");
  updDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
  updDesc.textContent =
    "The server can keep itself up to date. Edge gets every update as soon as it ships; Beta and Stable wait about a day and about three days first, for spaces that would rather let others go first. Updates install in seconds and never touch your data.";
  updSec.appendChild(updDesc);
  const updInfo = document.createElement("p");
  updInfo.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
  updSec.appendChild(updInfo);
  const autoCheck = switchRow(updSec, "Install updates automatically");
  const dlCheck = switchRow(updSec, "Download new versions automatically");
  const chanRow = document.createElement("div");
  chanRow.className = N.cls("row");
  const chanLabel = document.createElement("label");
  chanLabel.textContent = "Channel";
  const chanSelect = document.createElement("select");
  for (const [value, text] of [
    ["edge", "Edge — every update as it ships (recommended)"],
    ["beta", "Beta — waits about a day"],
    ["stable", "Stable — waits about three days"],
  ]) {
    const o = document.createElement("option");
    o.value = value;
    o.textContent = text;
    chanSelect.appendChild(o);
  }
  chanRow.append(chanLabel, chanSelect);
  updSec.appendChild(chanRow);
  // The major pin (update_major): follow the channel for minors/patches,
  // wait at a major-version boundary until the admin raises this.
  const majorRow = document.createElement("div");
  majorRow.className = "admin-row";
  const majorLabel = document.createElement("label");
  majorLabel.textContent = "Stay on major version";
  majorLabel.htmlFor = "adm-update-major";
  const majorInput = document.createElement("input");
  majorInput.type = "text";
  majorInput.id = "adm-update-major";
  majorInput.inputMode = "numeric";
  majorInput.placeholder = "any";
  majorInput.style.width = "72px";
  majorRow.append(majorLabel, majorInput);
  updSec.appendChild(majorRow);
  const majorHint = document.createElement("p");
  majorHint.style.cssText = "font-size:12px;color:var(--muted);margin:4px 0 12px";
  majorHint.textContent =
    "Leave empty to follow every release. With a number set, small updates keep arriving but a release crossing that major version waits for your say-so.";
  updSec.appendChild(majorHint);
  const updStatus = statusLine(updSec);

  const paintUpdateInfo = (update, channel, pin) => {
    const u = update || {};
    let line = `Running build ${u.build || "unknown"}`;
    if (pin) {
      line += ` — pinned to ${pin}; automatic updates are paused (pick a channel to resume)`;
    } else if (u.available_version && u.available_version !== u.build) {
      const label = u.available_semver ? `v${u.available_semver} (${u.available_version})` : u.available_version;
      line += ` — ${label} is available on ${channel}`;
      if (u.major_held) {
        line += ` (held: it crosses the major version this space stays on)`;
      } else if (u.bake_hours) {
        // The supply-chain safety hold: new releases wait before auto-installing.
        line += ` (auto-installs after a ${u.bake_hours}-hour safety hold)`;
      }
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

  const updState = { update: {}, channel: "edge", pin: "", major: "" };
  const saveUpdatePref = async (patch, revert, saved) => {
    if (await bridge.setUpdatePrefs(patch)) {
      flash(updStatus, saved);
      return true;
    }
    revert();
    flash(updStatus, "Couldn't save — try again.");
    return false;
  };
  majorInput.onchange = async () => {
    const v = majorInput.value.trim();
    if (v !== "" && !/^\d{1,4}$/.test(v)) {
      flash(updStatus, "Major version must be a number — or empty to follow everything.");
      majorInput.value = updState.major;
      return;
    }
    const prev = updState.major;
    const ok = await saveUpdatePref(
      { update_major: v },
      () => (majorInput.value = prev),
      v ? `Staying on major version ${v} — bigger jumps wait for you.` : "Following every release.",
    );
    if (ok) {
      updState.major = v;
      majorInput.value = v;
    }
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
  photoRow.className = N.cls("row");
  const photoImg = document.createElement("img");
  photoImg.className = N.cls("photo");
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
  altRow.className = N.cls("row");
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
    if (has)
      bridge.serverAvatarURL().then((url) => {
        if (url) photoImg.src = url;
        else photoImg.style.display = "none"; // sealed, no key to open it
      });
    photoPick.textContent = has ? "Change" : "Upload";
    paintPreview(nameInput.value.trim(), has, photoState.alt);
  };

  bridge.groupInfo().then((info) => {
    if (!info) return flash(spaceStatus, "Couldn't load settings — are you an admin?");
    nameInput.value = info.name || "";
    descInput.value = info.description || "";
    descFit();
    paintPreviewDesc();
    emailInput.value = info.email || "";
    invCheck.checked = !!info.userInvites;
    aiCheck.checked = info.aiEnabled !== false;
    botsCheck.checked = info.botsEnabled !== false;
    appsCheck.checked = info.appsEnabled !== false;
    memberAppsCheck.checked = info.memberAppsEnabled !== false;
    spaceCheck.checked = info.spaceInstallsAdmins === true;
    autoCheck.checked = !!info.updateAuto;
    dlCheck.checked = !!info.updateDownload;
    updState.channel = info.updateChannel || "edge";
    updState.update = info.update || {};
    updState.pin = info.updatePin || "";
    updState.major = info.updateMajor || "";
    chanSelect.value = updState.channel;
    majorInput.value = updState.major;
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
  delegateRow.className = `${N.cls("row")} ${N.cls("row-end")}`;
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
}
