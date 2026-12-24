// 🤖 homespacenames.js: the spaces list fills in the names it doesn't have.
// homespaces.js loads this when a row that has a key has no name. Quiet: no
// words, nothing waits on it, and a space that doesn't answer is simply asked
// again another time. The rules: spacenames.js.
import { fetchBlob, putBlob } from "/static/backup-core.js";
import { dekKey, state, vault } from "/static/homestate.js";
import { showNames } from "/static/homespaces.js";
import { chosenName, namelessSpaces, saveNames, withNames } from "/static/spacenames.js";

const PATIENCE_MS = 20000; // a sleeping space takes a while to wake
const AT_ONCE = 4;

let session = "";          // whose list these are about
const asked = new Set();   // addresses asked since the list last came into view
const unsaved = new Map(); // address -> a name read, and not yet in the saved list
let saving = Promise.resolve();

// lookUpNames runs whenever the list is drawn, and asks each space once.
export function lookUpNames() {
  if (!vault || !dekKey || !state.token) return;
  if (session !== state.token) { session = state.token; asked.clear(); unsaved.clear(); }
  const token = state.token, dek = dekKey;
  const here = () => !!vault && state.token === token && dekKey === dek;
  const queue = namelessSpaces(vault.obj.servers).filter((url) => !asked.has(url));
  for (const url of queue) asked.add(url);
  const next = async () => {
    while (queue.length && here()) {
      const url = queue.shift(), name = await ask(url);
      if (!name || !here()) continue;
      unsaved.set(url, name);
      if (withNames(vault.obj.servers, unsaved)) showNames();
      saving = saving.then(() => save(token, dek, here)).catch(() => { /* another time */ });
    }
  };
  for (let i = 0; i < AT_ONCE; i++) next();
}

// ask reads the public half of the space's /api/group. No token goes with it:
// the space learns nothing about who is looking.
async function ask(url) {
  try {
    const r = await fetch(new URL("/api/group", url), {
      credentials: "omit", cache: "no-store", redirect: "error", signal: AbortSignal.timeout(PATIENCE_MS),
    });
    return r.ok ? chosenName(await r.json(), url) : "";
  } catch { return ""; } // asleep, gone, or too old to answer us
}

async function save(token, dek, here) {
  if (!unsaved.size || !here()) return; // an earlier save took them all
  const names = new Map(unsaved);
  const done = await saveNames({
    names, dek, wanted: here,
    fetchBlob: () => fetchBlob(token),
    putBlob: (bytes, version) => putBlob(token, bytes, version),
  });
  if (!here()) return;
  for (const url of names.keys()) unsaved.delete(url);
  // Nobody else had changed the list, so this page still knows all of it, and
  // its next save (a new order, a star) goes straight in. If somebody had, that
  // save is told to look again, as it always was.
  if (done && vault.version === done.from) vault.version = done.version;
}

// Back from the space that was just named, in another tab: ask again.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState !== "visible") return;
  asked.clear();
  lookUpNames();
});
