// 🤖 settingsbridge.js: how Admin reads and changes the space's settings, split
// out of shell.js's admin bridge along its section seam. shell.js spreads
// settingsBridge() into setSetupBridge; Admin's page, its panel and the setup
// conversation use it.
//
//   sealed()     whether the name, photo and description are in a sealed blob
//                (docs/no-plaintext.md)
//   save(patch)  changes some of { name, description, admin_name, admin_email,
//                avatar_alt } in it, or the first, third and fourth of those
//                when it isn't sealed: "ok", "invalid" or "error"
import { adminAuth } from "/static/peoplebridge.js";
import { sealedBranding, session } from "/static/shellstate.js";

export function settingsBridge({ sealed, save }) {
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

  return {
    groupInfo: async () => {
      try {
        const [g, s] = await Promise.all([
          fetch(`/api/group?token=${encodeURIComponent(session.token)}`).then((r) => r.json()),
          fetch("/api/admin/settings", { headers: adminAuth() }).then((r) => (r.ok ? r.json() : Promise.reject())),
        ]);
        // Sealed: the readable set lives in the decrypted blob, not on the wire.
        const from = g.sealed && sealedBranding ? { ...g, ...sealedBranding, name_set: true } : g;
        return {
          name: from.name || "",
          nameSet: !!from.name_set,
          contact: from.admin_name || "",
          email: from.admin_email || "",
          description: from.description || "",
          sealed: !!g.sealed,
          avatar: !!g.avatar,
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
    // What isn't given is left as it is. The description has an endpoint of its
    // own, except while it's sealed: then it's in the blob with the rest.
    saveSpace: async ({ name, email, contact, description }) => {
      const patch = {};
      if (name !== undefined) patch.name = name;
      if (email !== undefined) patch.admin_email = email;
      if (contact !== undefined) patch.admin_name = contact;
      if (sealed() && description !== undefined) patch.description = description;
      const r = Object.keys(patch).length ? await save(patch) : "ok";
      if (r !== "ok" || sealed() || description === undefined) return r;
      const d = await send("POST", "/api/group-description", { description });
      return d.ok ? "ok" : d.status === 400 ? "invalid" : "error";
    },
    // The photo's description, without uploading the photo again.
    setAvatarAlt: async (alt) => (sealed() ? (await save({ avatar_alt: alt })) === "ok" : set({ avatar_alt: alt })),
    removeServerPhoto: async () => (await send("DELETE", "/api/admin/server-avatar")).ok,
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
    // Forgets the key to the space's names and photos (#785). The next person
    // to open the space makes a new one.
    resetSpaceKey: async () => (await send("POST", "/api/admin/instance-key/reset")).ok,
  };
}
