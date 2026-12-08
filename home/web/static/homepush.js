// 🤖 Approval pushes on the web (home/approvalpush.go; docs/accounts-and-
// recovery.md § Approval pushes): a signed-in, UNLOCKED browser can ask home
// to ping it — through the browser's own push service, with home's VAPID key
// — when another device asks to be approved, instead of waiting for its
// 15-second poll. The service worker (home-sw.js, served at /sw.js) shows a
// fixed, generic "A device wants to open your spaces"; the push itself carries nothing.
//
// What home learns: this browser's push endpoint and its two encryption
// parameters, filed under the account (new metadata, documented). Never a
// key that opens anything.
//
// Pure helpers first (Node-tested: home/test/homepush.test.mjs), then the
// browser plumbing. Everything fails soft — no push support, no permission,
// a blocked service worker — and the 15-second poll carries on regardless.

// pushBody turns a PushSubscription's JSON into home's register body.
export function pushBody(subJSON) {
  const keys = (subJSON && subJSON.keys) || {};
  if (!subJSON || typeof subJSON.endpoint !== "string" || !keys.p256dh || !keys.auth) return null;
  return { kind: "web", endpoint: subJSON.endpoint, p256dh: keys.p256dh, auth: keys.auth };
}

// vapidKeyBytes decodes home's base64url VAPID public key for subscribe().
export function vapidKeyBytes(b64) {
  const s = String(b64 || "").replace(/-/g, "+").replace(/_/g, "/");
  const pad = s + "===".slice((s.length + 3) % 4);
  const bin = atob(pad);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

// pushState names what the Your devices row shows: "unsupported" (no push
// here, or home doesn't offer it), "blocked" (the person said no in the
// browser), "on" (subscribed), or "off".
export function pushState({ supported, offered, permission, subscribed }) {
  if (!supported || !offered) return "unsupported";
  if (permission === "denied") return "blocked";
  return subscribed && permission === "granted" ? "on" : "off";
}

// REFRESH_MS: an "on" browser re-registers at most this often (home expires
// registrations it hasn't heard from in a while — approvalpush.go).
export const REFRESH_MS = 24 * 60 * 60 * 1000;

export function needsRefresh(lastMs, now = Date.now()) {
  return !(lastMs > 0) || now - lastMs >= REFRESH_MS;
}

// ---- the browser plumbing ------------------------------------------------------

const LAST_KEY = "home_push_registered";

export function pushSupported() {
  return typeof navigator !== "undefined" && "serviceWorker" in navigator &&
    typeof window !== "undefined" && "PushManager" in window && "Notification" in window;
}

let configCache = null;
// pushConfig: what home offers ({web_key, apns}); cached for the page's life.
export async function pushConfig() {
  if (configCache) return configCache;
  try {
    const r = await fetch("/api/push/config");
    configCache = r.ok ? await r.json() : { web_key: "" };
  } catch { configCache = { web_key: "" }; }
  return configCache;
}

async function registration() {
  return navigator.serviceWorker.register("/sw.js", { scope: "/" });
}

async function existingSubscription() {
  if (!pushSupported()) return null;
  try {
    const reg = await navigator.serviceWorker.getRegistration("/");
    return reg ? await reg.pushManager.getSubscription() : null;
  } catch { return null; }
}

async function postRegister(token, body) {
  const r = await fetch("/api/push/register", {
    method: "POST",
    headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  if (r.ok) { try { localStorage.setItem(LAST_KEY, String(Date.now())); } catch { /* refreshes sooner */ } }
  return r;
}

// currentPushState: for the Your devices row.
export async function currentPushState() {
  const supported = pushSupported();
  const cfg = supported ? await pushConfig() : { web_key: "" };
  const sub = await existingSubscription();
  return pushState({
    supported,
    offered: !!cfg.web_key,
    permission: supported ? Notification.permission : "denied",
    subscribed: !!sub,
  });
}

// enableApprovalPush: the person tapped "Turn on" (the permission prompt must
// come from a tap). True once home has the subscription.
export async function enableApprovalPush(token) {
  if (!pushSupported()) return false;
  const cfg = await pushConfig();
  if (!cfg.web_key) return false;
  if (await Notification.requestPermission() !== "granted") return false;
  const reg = await registration();
  await navigator.serviceWorker.ready;
  const sub = (await reg.pushManager.getSubscription()) || await reg.pushManager.subscribe({
    userVisibleOnly: true,
    applicationServerKey: vapidKeyBytes(cfg.web_key),
  });
  const body = pushBody(sub.toJSON());
  if (!body) return false;
  return (await postRegister(token, body)).ok;
}

// refreshApprovalPush: an unlocked visit keeps an existing subscription's
// registration alive at home (quietly; never prompts).
export async function refreshApprovalPush(token) {
  try {
    if (!pushSupported() || Notification.permission !== "granted") return;
    if (!needsRefresh(Number(localStorage.getItem(LAST_KEY) || "0"))) return;
    const sub = await existingSubscription();
    const body = sub && pushBody(sub.toJSON());
    if (body) await postRegister(token, body);
  } catch { /* the next visit retries */ }
}

// disableApprovalPush: "Turn off", and sign-out. Home forgets this browser's
// registration; the browser drops the subscription.
export async function disableApprovalPush(token) {
  try { localStorage.removeItem(LAST_KEY); } catch { /* nothing stored */ }
  if (token) {
    try {
      await fetch("/api/push/unregister", {
        method: "POST",
        headers: { Authorization: "Bearer " + token },
        signal: AbortSignal.timeout(5000), // sign-out must not hang on it
      });
    } catch { /* home expires it anyway */ }
  }
  const sub = await existingSubscription();
  if (sub) { try { await sub.unsubscribe(); } catch { /* gone already */ } }
}
