// 🤖 spacenames.js: finding out what a saved space with no name is called. Pure
// rules over injected reads and writes, so they run under Node
// (home/test/spacenames.test.mjs). When to look is homespacenames.js.
//
// A space made from home is saved the moment it's claimed, so its key is never
// lost, and that is before anyone has named it. The name is chosen later, inside
// the space, which has no way to write to this list. So the list asks: the
// browser reads the space's own name (home's server never learns which spaces
// someone holds) and saves it once.
import { openBlob, sealBlob } from "./crypto.js";
import { spaceName } from "./serverlist.js";

const MAX_NAME = 60; // the space's own limit (setGroup)

const nameless = (s) => !!(s && s.credentials && s.credentials.token) && !spaceName(s);

// namelessSpaces: the addresses of the spaces to ask. One with no key yet isn't
// asked: it's still waiting to be set up.
export function namelessSpaces(servers) {
  return (servers || []).filter(nameless).map((s) => s.url);
}

// chosenName: the name in a space's /api/group answer, or "". Only one that
// somebody chose: an unnamed space answers with a default, and a sealed one
// never tells a stranger its name. It's text from somewhere else, so anything
// that could break the line or turn the words around it is dropped.
export function chosenName(group, url) {
  if (!group || group.name_set !== true || group.sealed || typeof group.name !== "string") return "";
  const text = group.name.replace(/[\u202A-\u202E\u2066-\u2069]/g, "").replace(/[\p{Cc}\p{Zl}\p{Zp}\s]+/gu, " ").trim();
  return spaceName({ url, name: [...text].slice(0, MAX_NAME).join("").trim() });
}

// withNames puts names (a Map, address to name) on the entries that still have
// none, in place, and says whether any changed.
export function withNames(servers, names) {
  let changed = false;
  for (const s of servers || []) {
    if (!nameless(s) || !names.get(s.url)) continue;
    s.name = names.get(s.url);
    changed = true;
  }
  return changed;
}

// saveNames writes the names into the saved list as it stands now, not as this
// page last saw it: a change made anywhere else stays, and a space taken off the
// list isn't brought back. Returns { from, version } when it saved over version
// `from`, or null when there was nothing to do. Throws when home can't be
// reached, this tab's key no longer opens the list, or it kept changing.
export async function saveNames({ names, dek, fetchBlob, putBlob, wanted = () => true }) {
  for (let attempt = 0; attempt < 3; attempt++) {
    const got = await fetchBlob();
    if (!got) return null;
    const { obj, keys } = await openBlob(got.bytes, dek);
    if (!withNames(obj.servers, names)) return null;
    const bytes = await sealBlob(obj, dek, keys);
    if (!wanted()) return null;
    const version = await putBlob(bytes, got.version);
    if (version !== null) return { from: got.version, version };
  }
  throw new Error("could not save after retry");
}
