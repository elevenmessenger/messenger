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
  admin: ["adminpanel-joinlinks.js", "adminpanel-levels.js", "adminpanel-reports.js", "adminpanel.js", "adminpanelstyles.js", "invitelink.js"],
  adminpage: ["adminappsbridge.js", "adminappspage.js", "adminappswords.js", "adminask.js", "adminbotspage.js", "adminlevelsbridge.js", "adminlevelspage.js", "adminlevelwords.js", "adminlinkspage.js", "adminlinkwords.js", "adminoverview.js", "adminpage.js", "adminpanelstyles.js", "adminpeoplepage.js", "adminprofilepage.js", "adminreportspage.js", "adminreportwords.js", "adminrows.js", "adminserverpage.js", "adminspacewords.js", "adminwords.js", "aimodels.js", "invitelink.js"],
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
  if (PARTS[name]) await fetchFiles(PARTS[name]);
  return load();
}

// fetchFiles: all of them, or it fails. quiet is how many milliseconds may
// pass without hearing anything. Every piece of any of the files starts it
// again: on a slow connection some wait their turn behind the others. When it
// runs out they're all let go of, so asking again doesn't wait on the same
// request.
export async function fetchFiles(files, quiet = 0) {
  const stop = new AbortController();
  let timer;
  const heard = () => {
    clearTimeout(timer);
    if (quiet) timer = setTimeout(() => stop.abort(new Error(`nothing heard for ${quiet} ms`)), quiet);
  };
  heard();
  try {
    await Promise.all(files.map(async (file) => {
      const path = `/static/${file}`;
      const r = await fetch(import.meta.resolve ? import.meta.resolve(path) : path, { signal: stop.signal });
      if (!r.ok) throw new Error(`${path}: ${r.status}`);
      heard();
      // All of it, or it isn't kept.
      for (const body = r.body.getReader(); !(await body.read()).done;) heard();
    }));
  } finally {
    clearTimeout(timer);
  }
}
