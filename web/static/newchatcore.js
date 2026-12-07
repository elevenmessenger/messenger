// 🤖 The two synchronous lookups the shell needs at boot from the new-chat
// flow, split out of newchat.js so the picker itself can be fetched on
// first use (lazymod.js).
import { threads, ENABLE_MEMBER_APPS } from "/static/shellstate.js";
import { personalApps } from "/static/apps.js";

// The app pickers' view of the registry: with member-made apps off, App Studio
// (the make-your-own entry point) hides — deploys would 403 anyway. Member apps
// already deployed stay listed: like the wider apps gate, off only stops new
// use, it never breaks what members already rely on.
export function pickerApps() {
  return personalApps().filter((a) => ENABLE_MEMBER_APPS || a.name !== "appstudio");
}

// The existing DM thread with a person, if any. There's exactly one DM per pair
// (the server enforces it too), so starting a chat with someone you already DM
// should just reopen it — never spawn a second.
export function existingDM(userId) {
  return threads.find((t) => t.kind === "dm" && (t.members || []).includes(userId));
}
