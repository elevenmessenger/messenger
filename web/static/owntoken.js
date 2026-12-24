// 🤖 A token of this browser's own.
//
// The person's saved list (on their Eleven account) holds a token for this
// space. A browser that restores the space from the list, or has just saved
// itself to it, is holding that same token, and signing out would cancel it for
// the list and for every other browser restored from it. So at the next load,
// before anything connects, the browser asks the space for a token of its own
// and leaves the list's alone (internal/messenger/owntoken.go).
//
// If that fails, the browser carries on with the list's token and tries again
// at the next load.

const SESSION_KEY = "lchat_session";
// {token, pub, used, saved}: the token the list holds, as far as this browser
// knows. Kept so that saving again hands over the same one. Whose it is goes
// with it: another person's session in this browser has nothing to do with it.
// used: this browser has connected with it. saved: home confirmed the save (a
// save is noted here when it starts, and can still be cancelled there).
const LIST_KEY = "lchat_list_token";
const ENROLLED_KEY = "lchat_home_enrolled"; // backup.js
const PENDING_KEY = "lchat_home_enrol_pending"; // backup.js
const PENDING_SINCE_KEY = "lchat_home_enrol_since"; // backup.js
const PATIENCE_MS = 4000; // it holds up the first paint, so not for long

function read(key) {
  try { return JSON.parse(localStorage.getItem(key) || "null"); } catch { return null; }
}

// ownTokenDue is the rule, pure: this browser's token is the list's. One that
// saved itself before this existed left no record, and is taken to be sharing.
export function ownTokenDue({ session, listed, enrolled }) {
  if (!session || !session.token || !session.userPub) return false;
  if (listed && listed.pub === session.userPub) return listed.token === session.token;
  return !!enrolled;
}

export function sharesListToken(session = read(SESSION_KEY)) {
  let enrolled = false;
  try { enrolled = localStorage.getItem(ENROLLED_KEY) === "1"; } catch { /* private mode */ }
  return ownTokenDue({ session, listed: read(LIST_KEY), enrolled });
}

// noteListed records the token the list holds for this session.
export function noteListed(session, { used, saved = savedHere(session) }) {
  localStorage.setItem(LIST_KEY, JSON.stringify({ token: session.token, pub: session.userPub, used, saved }));
}

// confirmSaved: home says the save it was last handed went through.
export function confirmSaved() {
  setSaved(true);
  confirmedAt = Date.now();
}

// unconfirmSaved: a save is starting. The last one stops counting until home
// confirms this one: they may be saving again because the list lost the space,
// or be asked at home to choose between two keys and keep the other.
export function unconfirmSaved() {
  setSaved(false);
  confirmedAt = 0;
}

function setSaved(saved) {
  const listed = read(LIST_KEY);
  if (listed) localStorage.setItem(LIST_KEY, JSON.stringify({ ...listed, saved }));
}

// justSaved: home confirmed it moments ago, in front of whoever is here. Not
// kept, because it stops being certain.
let confirmedAt = 0;
const JUST_MS = 10 * 60 * 1000;
export const justSaved = (now = Date.now()) => now - confirmedAt < JUST_MS;

// savedHere: this session's own key was confirmed saved to the list. False for
// a browser that saved before this was recorded: all that one kept is a flag
// (backup.js isEnrolled) that outlived signing out, so it may be about the
// person before.
export function savedHere(session = read(SESSION_KEY)) {
  const listed = read(LIST_KEY);
  return !!(session && listed && listed.saved === true && listed.pub === session.userPub);
}

// tokenForList is what a save hands to the list: the token it was given before,
// so this browser's own never goes in, or this one if it's the first save.
export function tokenForList(session) {
  const listed = read(LIST_KEY);
  if (listed && listed.token && listed.pub === session.userPub) return listed.token;
  noteListed(session, { used: true });
  return session.token;
}

export const storedSession = () => read(SESSION_KEY);

// listedToken: the list's token for this browser's own key, if it isn't `mine`.
// The space drops a browser's token when it has been idle for long enough and
// others need the room (owntoken.go), and the list's still works then.
export function listedToken(mine) {
  const session = read(SESSION_KEY), listed = read(LIST_KEY);
  return session && listed && listed.pub === session.userPub && listed.token !== mine ? listed.token : "";
}

// useListedToken goes back to it. The next load takes a fresh one of our own.
export function useListedToken(mine) {
  const session = read(SESSION_KEY), token = listedToken(mine);
  if (token && session.token === mine) localStorage.setItem(SESSION_KEY, JSON.stringify({ ...session, token }));
}

// takeOwnToken swaps the stored session onto a token of its own. Never throws:
// a swap that didn't happen must not stop anyone getting in.
export async function takeOwnToken() {
  try {
    // One tab at a time, or two would each take one and the last to finish
    // would leave the other's behind.
    if (navigator.locks) await navigator.locks.request("lchat-own-token", { signal: AbortSignal.timeout(PATIENCE_MS) }, swap);
    else await swap();
  } catch { /* next load */ }
}

async function swap() {
  const session = read(SESSION_KEY);
  if (!sharesListToken(session)) return;
  const listed = read(LIST_KEY);
  const restored = listed && listed.pub === session.userPub && listed.used === false;
  // From here on this browser may connect with it, if this doesn't work out.
  noteListed(session, { used: true });
  const res = await fetch("/api/device/token", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, used: !restored }),
    signal: AbortSignal.timeout(PATIENCE_MS),
  });
  const { token } = res.ok ? await res.json() : {};
  const now = read(SESSION_KEY);
  if (!token || !now || now.token !== session.token) return;
  localStorage.setItem(SESSION_KEY, JSON.stringify({ ...now, token }));
}

// followOwnToken keeps a tab that was already open on the session's current
// token, when another tab has just swapped it.
export function followOwnToken(current, adopt) {
  window.addEventListener("storage", (e) => {
    if (e.key !== SESSION_KEY || !e.newValue) return;
    const next = read(SESSION_KEY), cur = current();
    if (next && next.token && cur && next.userPub === cur.userPub && next.token !== cur.token) adopt(next);
  });
}

// endOwnToken signs this browser out at the space, then forgets the session and
// the list's token with it. saved: this browser is still on the list's token,
// which the space must keep.
export async function endOwnToken(session) {
  await fetch("/api/device/signout", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token: session.token, saved: sharesListToken(session) }),
  }).catch(() => {});
}

// forgetSession: what this browser saved, or was saving, goes with whoever
// saved it. The next person here hasn't.
export function forgetSession() {
  for (const key of [SESSION_KEY, LIST_KEY, ENROLLED_KEY, PENDING_KEY, PENDING_SINCE_KEY]) localStorage.removeItem(key);
}
