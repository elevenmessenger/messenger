// 🤖 The home page's service worker — one job only: show "Approve a new
// device?" when home pushes that a device is asking to open your spaces
// (home/approvalpush.go; docs/accounts-and-recovery.md § Approval pushes).
// Served at /sw.js so its scope is the whole home origin.
//
// The words are FIXED here, never taken from the push: the payload is a
// generic marker, so a push can't carry a device's name, the code, or any
// text a compromised server chose. Tapping opens (or focuses) the home page
// on its approve view, where the inbox shows the request and the code.

const TITLE = "Approve a new device?";
const BODY = "A device is asking to open your spaces. Only approve it if you’re signing in there right now.";

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));

self.addEventListener("push", (event) => {
  event.waitUntil(self.registration.showNotification(TITLE, {
    body: BODY,
    tag: "eleven-approval", // a second ask replaces the first, never stacks
    renotify: true,
    icon: "/static/icon-192.png",
    data: { url: "/#approve" },
  }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const c of wins) {
      if (new URL(c.url).origin === self.location.origin) {
        await c.focus();
        c.postMessage({ type: "eleven-approval" });
        return;
      }
    }
    await self.clients.openWindow("/#approve");
  })());
});
