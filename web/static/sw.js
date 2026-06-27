// lchat service worker — handles Web Push.
//
// The push payload is the SAME ciphertext the server stores; it never sees
// plaintext. We decrypt here, in the browser, with the group key kept in
// IndexedDB (service workers can't read localStorage), so notifications can show
// real content while staying end-to-end encrypted.

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (e) => e.waitUntil(self.clients.claim()));

function b64urlToBytes(s) {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  while (s.length % 4) s += "=";
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

// Read a value from the "lchat" IndexedDB (shared with the page; see push.js).
function idbGet(key) {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open("lchat", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("kv");
    req.onsuccess = () => {
      const tx = req.result.transaction("kv", "readonly");
      const g = tx.objectStore("kv").get(key);
      g.onsuccess = () => resolve(g.result);
      g.onerror = () => reject(g.error);
    };
    req.onerror = () => reject(req.error);
  });
}

async function decryptBlob(blob, keyB64) {
  const key = await crypto.subtle.importKey(
    "raw", b64urlToBytes(keyB64), "AES-GCM", false, ["decrypt"]
  );
  const data = b64urlToBytes(blob);
  const pt = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: data.slice(0, 12) }, key, data.slice(12)
  );
  return JSON.parse(new TextDecoder().decode(pt));
}

self.addEventListener("push", (event) => {
  event.waitUntil(handlePush(event));
});

async function handlePush(event) {
  // Don't notify if the chat is already open and focused — they'll see it live.
  const wins = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
  if (wins.some((c) => c.visibilityState === "visible" && c.focused)) return;

  let title = "New message";
  let body = "Open the chat to read it";
  try {
    const data = event.data ? event.data.json() : {};
    const keyB64 = await idbGet("groupKey");
    if (data.blob && keyB64) {
      const msg = await decryptBlob(data.blob, keyB64);
      title = msg.name || "New message";
      body = msg.text || "";
    }
  } catch (e) {
    // Fall back to the generic notification above.
  }

  await self.registration.showNotification(title, {
    body,
    icon: "/static/icon-192.png",
    badge: "/static/icon-192.png",
    tag: "lchat-message",
    renotify: true,
  });
}

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(
    (async () => {
      const wins = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
      for (const c of wins) {
        if ("focus" in c) return c.focus();
      }
      if (self.clients.openWindow) return self.clients.openWindow("/");
    })()
  );
});
