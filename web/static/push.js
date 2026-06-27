// Client-side Web Push: registers the service worker, stashes the group key in
// IndexedDB (so the SW can decrypt push payloads), and runs the subscribe flow.

function idbSet(key, value) {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open("lchat", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("kv");
    req.onsuccess = () => {
      const tx = req.result.transaction("kv", "readwrite");
      tx.objectStore("kv").put(value, key);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    };
    req.onerror = () => reject(req.error);
  });
}

function urlB64ToUint8Array(b64) {
  const pad = "=".repeat((4 - (b64.length % 4)) % 4);
  const base64 = (b64 + pad).replace(/-/g, "+").replace(/_/g, "/");
  const raw = atob(base64);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

const isiOS = /iphone|ipad|ipod/i.test(navigator.userAgent);
const isStandalone =
  window.matchMedia("(display-mode: standalone)").matches ||
  window.navigator.standalone === true;

export async function initPush(session, btn) {
  if (!("serviceWorker" in navigator)) return;

  // The service worker decrypts push payloads with this.
  try {
    await idbSet("groupKey", session.key);
  } catch (e) {
    console.warn("idb set failed", e);
  }

  // iOS only delivers web push to installed (home-screen) PWAs — and a plain
  // Safari tab doesn't even expose PushManager, so check this BEFORE that guard.
  if (isiOS && !isStandalone) {
    setStatus(btn, "ios");
    return;
  }
  if (!("PushManager" in window) || !("Notification" in window)) return;

  let reg;
  try {
    reg = await navigator.serviceWorker.register("/sw.js");
  } catch (e) {
    console.warn("service worker registration failed", e);
    return;
  }

  btn.onclick = async () => {
    if (Notification.permission === "default") {
      const perm = await Notification.requestPermission();
      if (perm !== "granted") return setStatus(btn, "denied");
    }
    if (Notification.permission === "granted") await subscribe(reg, session, btn);
    else setStatus(btn, "denied");
  };

  const existing = await reg.pushManager.getSubscription();
  if (existing && Notification.permission === "granted") {
    await sendSubscription(session.token, existing); // keep server in sync
    setStatus(btn, "on");
  } else if (Notification.permission === "granted") {
    await subscribe(reg, session, btn);
  } else if (Notification.permission === "denied") {
    setStatus(btn, "denied");
  } else {
    setStatus(btn, "ask");
  }
}

async function subscribe(reg, session, btn) {
  try {
    const { publicKey } = await (await fetch("/api/push/vapid")).json();
    const sub = await reg.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: urlB64ToUint8Array(publicKey),
    });
    await sendSubscription(session.token, sub);
    setStatus(btn, "on");
  } catch (e) {
    console.warn("push subscribe failed", e);
    setStatus(btn, "ask");
  }
}

function sendSubscription(token, sub) {
  return fetch("/api/push/subscribe", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token, subscription: sub }),
  });
}

function setStatus(btn, state) {
  if (!btn) return;
  btn.classList.remove("hidden");
  const text = {
    on: "🔔 On",
    ask: "🔔 Notify me",
    denied: "🔕 Blocked",
    ios: "🔔 Add to Home Screen",
  };
  btn.textContent = text[state] || "";
  btn.title =
    state === "denied"
      ? "Notifications are blocked — turn them on in your browser settings"
      : state === "ios"
      ? "On iPhone/iPad, add this page to your Home Screen, then open it to enable notifications"
      : "";
}
