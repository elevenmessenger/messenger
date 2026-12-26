// 🤖 settingsbridge.js: how Admin reads and changes the space's settings, split
// out of shell.js's admin bridge along its section seam. shell.js spreads
// settingsBridge into setSetupBridge; Admin's page, its panel and the setup
// conversation use it.
//
// The name, photo, description and contact may be sealed: sealedbranding.js reads
// and changes those either way.
import { startWithNewKey } from "/static/newspacekey.js";
import { adminAuth } from "/static/peoplebridge.js";
import { readBranding, removeBrandingPhoto, saveBranding } from "/static/sealedbranding.js";

const send = async (method, path, body) => {
  try {
    return await fetch(path, { method, headers: adminAuth(), body: body && JSON.stringify(body) });
  } catch {
    return { ok: false, status: 0 };
  }
};
// set changes only what it's given: an admin on another device may have
// changed the rest.
const set = async (patch) => (await send("POST", "/api/admin/settings", patch)).ok;

export const settingsBridge = {
  groupInfo: async () => {
    try {
      const [{ g, sealed, branding }, s] = await Promise.all([
        readBranding(),
        fetch("/api/admin/settings", { headers: adminAuth() }).then((r) => (r.ok ? r.json() : Promise.reject())),
      ]);
      // Sealed and not opened here, there's no name to show: the server's is a stand-in.
      const from = sealed ? { ...g, name: "", ...branding } : g;
      return {
        name: from.name || "",
        nameSet: !!from.name_set,
        contact: from.admin_name || "",
        email: from.admin_email || "",
        description: from.description || "",
        sealed,
        avatar: !!g.avatar,
        avatarAt: g.avatar_at || 0, // when it was last changed
        avatarAlt: from.avatar_alt || "",
        userInvites: !!s.user_invites,
        // Feature gates (default on — a missing field is an older server).
        aiEnabled: s.ai_enabled !== false,
        botsEnabled: s.bots_enabled !== false,
        appsEnabled: s.apps_enabled !== false,
        memberAppsEnabled: s.member_apps_enabled !== false,
        // Space-install policy (default off — everyone may add space-wide).
        spaceInstallsAdmins: s.space_installs_admins === true,
        updateAuto: !!s.update_auto,
        updateDownload: !!s.update_download,
        updateChannel: s.update_channel || "edge",
        updatePin: s.update_pin || "",
        updateMajor: s.update_major || "",
        update: s.update || {},
      };
    } catch {
      return null;
    }
  },
  // What isn't given is left as it is: "ok", "invalid" or "error".
  saveSpace: ({ name, email, contact, description }) => {
    const patch = { name, admin_email: email, admin_name: contact, description };
    for (const key of Object.keys(patch)) if (patch[key] === undefined) delete patch[key];
    return saveBranding(patch);
  },
  // The photo's description, without uploading the photo again.
  setAvatarAlt: async (alt) => (await saveBranding({ avatar_alt: alt })) === "ok",
  removeServerPhoto: removeBrandingPhoto,
  // Feature gates: ai_enabled, bots_enabled, apps_enabled and the like. What
  // they hide and show follows on the next page load.
  setFeatures: set,
  // update_auto, update_download, update_channel, update_pin, update_major.
  setUpdatePrefs: set,
  // How many devices a test notification went to, or null.
  testPush: async () => {
    const r = await send("POST", "/api/admin/test-push");
    return r.ok ? (await r.json()).sent : null;
  },
  // Forgets the key to the space's names and photos (#785) and makes a new one:
  // "made", "forgotten" or "".
  resetSpaceKey: startWithNewKey,
};
