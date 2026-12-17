// 🤖 Tests for the chat page's Web Push helpers (web/static/push.js): turning
// notifications off has to actually stick — the server is told, the browser
// drops its subscription, and the boot-time self-heal (registerSW) never
// quietly turns them back on.
//   node --test test/push.test.mjs
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- a minimal browser: just the surfaces push.js touches ----
let store, calls, permission, currentSub, fetchImpl, vapidGate;

function fakeSub(endpoint = "https://push.example/sub1") {
  const sub = {
    endpoint,
    options: { applicationServerKey: new Uint8Array(65).fill(7).buffer },
    unsubscribed: false,
    async unsubscribe() {
      sub.unsubscribed = true;
      if (currentSub === sub) currentSub = null;
      calls.push(["browser-unsubscribe", endpoint]);
      return true;
    },
    toJSON() {
      return { endpoint };
    },
  };
  return sub;
}

const reg = {
  pushManager: {
    async getSubscription() {
      return currentSub;
    },
    async subscribe() {
      currentSub = fakeSub();
      calls.push(["browser-subscribe"]);
      return currentSub;
    },
  },
};

function define(name, value) {
  Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
}
define("navigator", {
  userAgent: "Mozilla/5.0 (X11; Linux x86_64)",
  serviceWorker: {
    register: async () => reg,
    getRegistration: async () => reg,
    get ready() {
      return Promise.resolve(reg);
    },
  },
});
define("Notification", {
  get permission() {
    return permission;
  },
  requestPermission: async () => permission,
});
define("window", {
  PushManager: function () {},
  Notification: globalThis.Notification,
  navigator: globalThis.navigator,
  matchMedia: () => ({ matches: false }),
});
define("localStorage", {
  getItem: (k) => (k in store ? store[k] : null),
  setItem: (k, v) => (store[k] = String(v)),
  removeItem: (k) => delete store[k],
});
// The VAPID key matching fakeSub's applicationServerKey (65 bytes of 7).
const VAPID = Buffer.from(new Uint8Array(65).fill(7)).toString("base64url");
define("fetch", (url, opts) => fetchImpl(url, opts));

function defaultFetch(url, opts = {}) {
  calls.push(["fetch", url, opts.body ? JSON.parse(opts.body) : undefined]);
  if (url === "/api/push/vapid") {
    const answer = { json: async () => ({ publicKey: VAPID }) };
    return vapidGate ? vapidGate.then(() => answer) : Promise.resolve(answer);
  }
  return Promise.resolve({ ok: true, json: async () => ({ ok: true }) });
}

const push = await import("../web/static/push.js");
const session = { token: "tok-1" };

beforeEach(() => {
  store = {};
  calls = [];
  permission = "granted";
  currentSub = null;
  vapidGate = null;
  fetchImpl = defaultFetch;
});

test("unsubscribePush tells the server, drops the browser subscription, and remembers", async () => {
  currentSub = fakeSub();
  await push.unsubscribePush(session);
  const post = calls.find((c) => c[1] === "/api/push/unsubscribe");
  assert.deepEqual(post[2], { token: "tok-1", endpoint: "https://push.example/sub1" });
  assert.ok(calls.some((c) => c[0] === "browser-unsubscribe"));
  assert.equal(currentSub, null);
  assert.equal(push.pushOptedOut(), true);
});

test("unsubscribePush still unsubscribes the browser when the server call fails", async () => {
  currentSub = fakeSub();
  fetchImpl = () => Promise.reject(new TypeError("offline"));
  await push.unsubscribePush(session);
  assert.equal(currentSub, null);
  assert.equal(push.pushOptedOut(), true);
});

test("unsubscribePush gives the server call a timeout", async () => {
  currentSub = fakeSub();
  let signal;
  fetchImpl = (url, opts) => {
    signal = opts.signal;
    return Promise.resolve({ ok: true });
  };
  await push.unsubscribePush(session);
  assert.ok(signal instanceof AbortSignal, "the unsubscribe fetch carries an abort signal");
});

test("registerSW does not re-subscribe while opted out, even with permission granted", async () => {
  store[push.PUSH_OFF_KEY] = "1";
  await push.registerSW(session);
  assert.ok(!calls.some((c) => c[0] === "browser-subscribe"));
  assert.ok(!calls.some((c) => c[1] === "/api/push/subscribe"));
  assert.equal(push.pushOptedOut(), true);
});

test("registerSW self-heals the subscription when not opted out", async () => {
  await push.registerSW(session);
  assert.ok(calls.some((c) => c[0] === "browser-subscribe"));
  assert.ok(calls.some((c) => c[1] === "/api/push/subscribe"));
});

test("an explicit turn-on clears the opt-out, so registerSW resumes self-healing", async () => {
  store[push.PUSH_OFF_KEY] = "1";
  assert.equal(await push.subscribePush(session), "on");
  assert.equal(push.pushOptedOut(), false);
  currentSub = null; // e.g. the browser expired it
  calls = [];
  await push.registerSW(session);
  assert.ok(calls.some((c) => c[0] === "browser-subscribe"));
});

test("a failed turn-on leaves the opt-out in place", async () => {
  store[push.PUSH_OFF_KEY] = "1";
  fetchImpl = () => Promise.reject(new TypeError("offline"));
  assert.equal(await push.subscribePush(session), "error");
  assert.equal(push.pushOptedOut(), true);
});

test("turning off mid-registerSW wins: the in-flight self-heal doesn't re-subscribe", async () => {
  let open;
  vapidGate = new Promise((r) => (open = r));
  const booting = push.registerSW(session); // suspended on /api/push/vapid
  await new Promise((r) => setTimeout(r, 0));
  await push.unsubscribePush(session); // nothing to drop yet; sets the flag
  open();
  await booting;
  assert.equal(currentSub, null);
  assert.ok(!calls.some((c) => c[0] === "browser-subscribe"));
  assert.ok(!calls.some((c) => c[1] === "/api/push/subscribe"));
  assert.equal(push.pushOptedOut(), true);
});
