// 🤖 adminappswords.js: the words on Admin's Apps and bots pages, and what
// decides between them, kept free of the DOM so they can be tested
// (test/adminappswords.test.mjs). A change goes through copy review.
import { formatBytes } from "./format.js";
import { dateOf } from "./adminwords.js";

// ---- what the space allows ----
export const INTRO = "Turning something off stops new use. Chats that already have it keep working.";
export const EVERYONE = "For everyone";
export const AI = "AI replies";
export const AI_OFF = "Bots will only answer commands.";
export const WHO = "Who can add apps for everyone";
export const ANYONE = "Anyone";
export const ADMINS = "Only admins";
export const MAKE = "Members can make";
export const OWN = "Their own apps";
export const SET_UP = "Set up by admins";
export const HOOKS = "Incoming webhooks";

// ---- bots ----
export const ADD_BOT = "Add a bot…";
export const ADD_TITLE = "Add a bot";
export const ADD_YES = "Add this bot";
export const ADD_INTRO = "A bot added here runs on a computer or server of yours. Once it’s added, you’ll get a link to give it.";
export const NO_BOTS = "No bots yet.";
export const BOTS_OFF = "To add a bot, turn on Bots in Apps and bots first.";
export const MENTION = "Answers when it’s mentioned";
export const BY_NAME = "Also answers to its name";
export const WHAT = "What it does";
export const WHAT_HINT = "In a few words, for members.";
export const HOW = "How it should behave";
export const HOW_HINT = "Leave this empty for a friendly default.";
export const KNOWS = "What it should always know";
export const KNOWS_HINT = "House rules, or answers to things people often ask.";
export const GROUPS = "In groups";
export const LISTED = "List it in New chat";
export const LISTED_SUB = "So any member can start a chat with it.";
export const NEED_NAME = "Give the bot a name first.";
export const ADD_FAILED = "The bot couldn’t be added. Try again.";
export const LINK = "This is the link for the computer it runs on. It works once, and won’t be shown again.";
export const NEW_LINK = "Make a new link";
export const NEW_LINK_SUB = "For the computer it runs on.";
export const REMOVE_BOT = "Remove this bot";
export const removeBot = (name) => `Remove ${name}? Its messages will be deleted too. This can’t be undone.`;

// ---- installed apps ----
export const INSTALLED = "Installed apps";
export const WARNING = "An installed app can read everything the person using it can read. Only install one you trust.";
export const NO_APPS = "No apps installed yet.";
export const FROM_FILE = "Install from a file…";
export const PASTE = "Paste the code…";
export const PASTE_TITLE = "Paste the code";
export const PASTE_NAME = "Name";
export const PASTE_CODE = "Code";
export const BAD_NAME = "App names are lowercase letters, digits, and dashes only.";
export const NO_CODE = "The app source is empty.";
export const UNREADABLE = "Couldn't read that file.";
export const NOT_INSTALLED = "Couldn't install that app.";
export const NOT_DELETED = "Couldn't delete that app.";
export const SOURCE = "View source";
export const DELETE = "Delete this app";
export const ON_SERVER = "This one was put in a folder on the server, so it can only be deleted there.";
export const installed = (name) => `Installed ${name}. People will have it the next time they open Eleven or reload the page.`;
export const deleteApp = (name) => `Delete the app “${name}” for everyone?`;

// What an app is called comes from its file, and it's part of an address
// (customAppName in internal/messenger/customapps.go).
export const nameFrom = (file) => file.replace(/\.js$/i, "").toLowerCase();
export const validName = (name) => /^[a-z0-9-]+$/.test(name);

// appLine: one from the server's own folder has no version.
export function appLine({ version, size, updated_at }, now = Date.now()) {
  return [version && `Version ${version.toLocaleString()}`, formatBytes(size), `updated ${dateOf(updated_at, now)}`].filter(Boolean).join(", ");
}

// ---- where the pages are, after #admin/apps/ ----
// A bot's id and an app's name are both free to be "new", so each says which
// it is.
export const BOTS = "bots", NEW_BOT = "new", APPS = "installed", PASTED = "paste";
export const botAt = (id) => "bot-" + id;
export const appAt = (name) => "app-" + name;
export const botIn = (at) => (at.startsWith("bot-") ? at.slice(4) : "");
export const appIn = (at) => (at.startsWith("app-") ? at.slice(4) : "");
// aboutApps: these need the list of installed apps, the rest the settings.
export const aboutApps = (at) => at === APPS || at === PASTED || !!appIn(at);
