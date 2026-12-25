// 🤖 Stand-ins for the shell's tap-only surfaces: the thread ⋮ menu
// (groupactions.js) and the new-chat picker (newchat.js). Each is fetched the
// first time one of its functions is called, not at boot (lazymod.js). Their
// synchronous pieces load eagerly instead: renamebanner.js and newchatcore.js
// (re-exported here so the shell takes all of them from one import).
import { lazyFns } from "/static/lazymod.js";

export { existingDM, pickerApps } from "/static/newchatcore.js";

export const { editGroup, showMembers, viewProfile, confirmRemoveFromSpace, showSpaceInfo, closeChat, endConversation, toggleMute, togglePin, addPeople, manageGroupApps, leaveGroup, openOrCreateDM } = lazyFns(
  "groupactions", () => import("/static/groupactions.js"),
  ["editGroup", "showMembers", "viewProfile", "confirmRemoveFromSpace", "showSpaceInfo", "closeChat", "endConversation", "toggleMute", "togglePin", "addPeople", "manageGroupApps", "leaveGroup", "openOrCreateDM"],
);

export const { showNewChat, showMembership, showDiscover, showApps, createThread } = lazyFns(
  "newchat", () => import("/static/newchat.js"),
  ["showNewChat", "showMembership", "showDiscover", "showApps", "createThread"],
);
