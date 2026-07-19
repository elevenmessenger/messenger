// smoke.mjs — a tiny DOM shim + smoke test for the family member apps. The
// static linter (tools/check-app.mjs) can't catch RUNTIME crashes (a bad
// helper signature, a null deref in render); this imports each app for real,
// runs render() against a fake DOM, and folds one synthetic event of every
// type twice (idempotence), catching the crash class. Not a correctness proof
// — a smoke alarm. Run: node web/static/apps-disabled/family/smoke.mjs
class El {
  constructor(tag) { this.tagName = (tag || "div").toUpperCase(); this.children = []; this.style = {}; this.dataset = {};
    this._attrs = {}; this._cls = new Set(); this._on = {}; this.textContent = ""; this.value = ""; this.scrollTop = 0; }
  set className(v) { this._cn = v; } get className() { return this._cn || ""; }
  get classList() { const s = this._cls; return { add: (...c) => c.forEach((x) => s.add(x)), remove: (...c) => c.forEach((x) => s.delete(x)), toggle: (c, on) => (on ? s.add(c) : s.delete(c)), contains: (c) => s.has(c) }; }
  setAttribute(k, v) { this._attrs[k] = v; } getAttribute(k) { return this._attrs[k]; } removeAttribute(k) { delete this._attrs[k]; }
  appendChild(c) { this.children.push(c); return c; }
  append(...cs) { cs.forEach((c) => this.children.push(c)); }
  prepend(...cs) { this.children.unshift(...cs); }
  replaceChildren(...cs) { this.children = cs; }
  insertBefore(c) { this.children.push(c); return c; }
  addEventListener(type, fn) { (this._on[type] = this._on[type] || []).push(fn); }
  removeEventListener() {} dispatch(type, evt) { for (const fn of this._on[type] || []) fn(evt); }
  remove() {} focus() {} blur() {} click() {}
  querySelector() { return null; } querySelectorAll() { return []; }
  closest() { return null; } getBoundingClientRect() { return { top: 0, left: 0, width: 0, height: 0, bottom: 0, right: 0 }; }
  contains() { return false; } setSelectionRange() {}
}
// Walk the rendered tree firing onclick on every button and Enter-keydown on
// every input, so the harness exercises the real interaction wiring (and a stray
// <form> element would surface as tagName FORM).
function interact(node, seenForm) {
  if (!(node instanceof El)) return seenForm;
  if (node.tagName === "FORM") seenForm.form = true;
  const noop = () => {};
  if (typeof node.onclick === "function") node.onclick({ preventDefault: noop, stopPropagation: noop, target: node, currentTarget: node });
  if (node._on.keydown) node.dispatch("keydown", { key: "Enter", shiftKey: false, preventDefault: noop, target: node });
  if (typeof node.onsubmit === "function") node.onsubmit({ preventDefault: noop, target: node });
  for (const c of node.children.slice()) interact(c, seenForm);
  return seenForm;
}
const doc = {
  head: new El("head"), body: new El("body"), documentElement: new El("html"),
  visibilityState: "visible",
  createElement: (t) => new El(t), createElementNS: (_n, t) => new El(t),
  createTextNode: (t) => ({ nodeType: 3, textContent: String(t) }),
  createDocumentFragment: () => new El("fragment"),
  querySelector: () => null, querySelectorAll: () => [], getElementById: () => null,
  addEventListener() {}, removeEventListener() {},
};
globalThis.document = doc;
globalThis.window = globalThis;
globalThis.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {} });
globalThis.requestAnimationFrame = (fn) => { fn(0); return 0; };
globalThis.cancelAnimationFrame = () => {};
globalThis.getComputedStyle = () => ({ getPropertyValue: () => "" });
try { if (!globalThis.navigator) globalThis.navigator = { userAgent: "node", language: "en-GB" }; } catch {}

import { readFileSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const STATIC = resolve(HERE, "..", ".."); // web/static
const APPS_URL = pathToFileURL(resolve(STATIC, "apps.js")).href;
const FMT_URL = pathToFileURL(resolve(STATIC, "format.js")).href;
// Load an app by rewriting its two allowed relative imports to absolute URLs,
// so a file nested under family/ still resolves the real framework modules.
async function importApp(name) {
  let src = readFileSync(resolve(HERE, name + ".js"), "utf8");
  src = src.replace(/from\s+["']\.\.\/apps\.js["']/g, `from ${JSON.stringify(APPS_URL)}`)
           .replace(/from\s+["']\.\.\/format\.js["']/g, `from ${JSON.stringify(FMT_URL)}`);
  return import("data:text/javascript," + encodeURIComponent(src));
}

const NAMES = process.argv.slice(2);
if (!NAMES.length) { console.error("usage: node smoke.mjs <app> [<app>...]"); process.exit(2); }

let idc = 0;
function makeCtx(app, getState) {
  return {
    ev: app.ns.ev, cls: app.ns.cls, id: () => "id-" + (++idc),
    me: "u-self", meName: "You", threadId: "t-1", place: "you",
    emit: () => {}, emitEphemeral: () => {},
    schedule: async () => "sid-1", unschedule: async () => {},
    getState, interval: () => {}, onCleanup: () => {},
    reply: () => {}, panel: async () => true, insertText: () => {}, open: () => {},
  };
}
// A grab-bag event carrying every field any app might read; harmless extras.
const evFor = (type, i) => ({
  type, id: "ev-" + i, ts: Date.now() - i * 86400000, uid: i % 2 ? "u-self" : "u-2", name: i % 2 ? "You" : "Sam",
  text: "sample text", note: "a note", label: "L", title: "Trip", book: "The Hobbit",
  amount: i % 3 === 0 ? -4.5 : 12.5, minutes: i % 3 === 0 ? -20 : 30, points: 2, goal: 5, reward: "ice cream",
  kid: "Kid " + (i % 2), recipient: "Mum", idea: "a nice book https://example.com", to: "Dad",
  kind: ["rose", "bud", "thorn"][i % 3], mood: "😄", status: ["approved", "declined", "pending"][i % 3],
  day: ["mon", "tue", "wed"][i % 3], meal: "Pasta bake", people: ["Alex", "Sam"], task: "Bins",
  where: "School", when: Date.now() + (i + 1) * 3600000, i: i % 9, mark: "x", sid: "sid-1",
  forUid: i % 2 ? "u-2" : "u-self", forName: i % 2 ? "Sam" : "You", gift: "a nice gift", wishId: "", bought: i % 2 === 0,
  deck: Array.from({ length: 12 }, (_, k) => ({ id: k, emoji: ["🍎", "🍌", "🍇", "🍓", "🥝", "🍑"][Math.floor(k / 2)] })),
});

let fails = 0;
for (const name of NAMES) {
  try {
    const mod = await importApp(name);
    const app = mod.app;
    if (!app) throw new Error("module exports no `app`");
    let state = app.initialState();
    const ctx = makeCtx(app, () => state);
    const root = new El("div");
    app.render(state, root, ctx); // empty-state render
    const seen = { form: false };
    interact(root, seen);
    // Fold each event type twice (idempotence) and re-render after each type.
    for (const type of app.types) {
      const handler = app.events[type];
      for (let pass = 0; pass < 2; pass++) {
        const next = handler(state, evFor(type, app.types.indexOf(type) + pass), { id: "m", ts: Date.now() });
        if (next == null || typeof next !== "object") throw new Error(`reducer ${type} returned ${next}`);
        state = next;
      }
      app.render(state, root, ctx);
      interact(root, seen); // click buttons + Enter on inputs; catch crashes
    }
    if (seen.form) throw new Error("uses a <form> element — sandbox has no allow-forms; use a div + button + keydown");
    // Exercise commands (raw-string arg) if any.
    for (const [cname, c] of Object.entries(app.commands || {})) {
      try { c.run && c.run("sample arg", ctx); } catch (e) { throw new Error(`command ${cname}: ${e.message}`); }
    }
    console.log(`PASS  ${name} — render + ${app.types.length} event type(s) + ${Object.keys(app.commands || {}).length} command(s)`);
  } catch (e) {
    console.log(`FAIL  ${name} — ${e.message}`);
    fails++;
  }
}
console.log(fails ? `\n${fails} app(s) crashed` : "\nall apps smoke-clean");
process.exit(fails ? 1 : 0);
