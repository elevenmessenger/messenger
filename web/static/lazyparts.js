// 🤖 lazyparts: fetching a surface's files before importing them.
//
// Some browsers (Chrome 151) remember an import that failed. If the connection
// dropped the first time someone opened New chat, every later press failed too,
// without asking the server, until the page was reloaded. A fetch that failed
// can simply be made again. So all of a surface's files are fetched first, and
// the import then finds them in the browser's cache.

// PARTS is, for each surface, the files the chats haven't loaded already.
// Don't work a row out by hand: test/lazyparts.test.mjs does, and prints it.
export const PARTS = {
  admin: ["adminpanel-joinlinks.js", "adminpanel-levels.js", "adminpanel-reports.js", "adminpanel.js", "invitelink.js"],
  agents: ["agentsui.js"],
  appstudio: ["appstudioui.js"],
  connect: ["connectui.js"],
  dnsimple: ["dnsimpleui.js"],
  github: ["githubui.js"],
  groupactions: ["adminwords.js", "groupactions.js", "removeperson.js"],
  hubspot: ["hubspotui.js"],
  linear: ["linearui.js"],
  newchat: ["newchat.js"],
  stripe: ["stripeui.js"],
  vault: ["vaultcrypto.js", "vaultui.js"],
  webhooks: ["webhooksui.js"],
};

// fetchFirst: every file of a surface, and then load() to import it. One
// without a row (somebody's own app) is imported as it is.
export async function fetchFirst(name, load) {
  if (PARTS[name]) await Promise.all(PARTS[name].map(fetchPart));
  return load();
}

async function fetchPart(file) {
  const path = `/static/${file}`;
  const r = await fetch(import.meta.resolve ? import.meta.resolve(path) : path);
  if (!r.ok) throw new Error(`${path}: ${r.status}`);
  await r.arrayBuffer(); // all of it, or it isn't kept
}
