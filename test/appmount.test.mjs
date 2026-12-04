// 🤖 appmount.test.mjs — lazyRender (web/static/appmount.js), the render for an
// app whose surface is fetched on first open, run against a minimal fake DOM.
// What matters: a late fetch never paints into a pane another render has since
// taken, a failed fetch retries on the next open, and once loaded the render is
// synchronous again (live folds re-render without a flash).
import { test } from "node:test";
import assert from "node:assert";

class FakeEl {
  constructor(tag) {
    this.tagName = tag;
    this.attrs = {};
    this.childNodes = [];
    this.isConnected = true;
    this.style = {};
    this._text = "";
  }
  setAttribute(k, v) { this.attrs[k] = v; }
  removeAttribute(k) { delete this.attrs[k]; }
  appendChild(n) { this.childNodes.push(n); return n; }
  get textContent() { return this._text; }
  set textContent(v) { this._text = v; this.childNodes = []; }
}
const head = new FakeEl("head");
globalThis.document = {
  head,
  createElement: (tag) => new FakeEl(tag),
  getElementById: (id) => head.childNodes.find((n) => n.id === id) || null,
};

const { lazyRender, paneMounts } = await import("../web/static/appmount.js");

const tick = () => new Promise((r) => setTimeout(r, 0));
const ctx = (state) => ({ getState: () => state });
// Stand in for renderApp: it stamps the pane before calling render.
const mount = (render, el, state) => {
  paneMounts.set(el, {});
  render(state, el, ctx(state));
};

test("renders once the module arrives, then stays synchronous", async () => {
  let loads = 0;
  const drawn = [];
  const render = lazyRender("t1", async () => {
    loads++;
    return { styles: ".t1{}", render: (s, el) => { drawn.push(s.n); el.appendChild({ n: s.n }); } };
  });
  const el = new FakeEl("div");
  mount(render, el, { n: 1 });
  assert.deepStrictEqual(drawn, [], "nothing until the fetch resolves");
  assert.strictEqual(el.attrs["aria-busy"], "true");
  await tick();
  assert.deepStrictEqual(drawn, [1]);
  assert.strictEqual(el.attrs["aria-busy"], undefined);
  assert.ok(document.getElementById("app-style-t1-ui"), "the UI module's styles are injected");
  mount(render, el, { n: 2 });
  assert.deepStrictEqual(drawn, [1, 2], "a later render is synchronous");
  assert.strictEqual(loads, 1);
});

test("a pane taken by a later render is left alone", async () => {
  let resolve;
  const drawn = [];
  const render = lazyRender("t2", () => new Promise((r) => (resolve = r)));
  const el = new FakeEl("div");
  mount(render, el, { n: 1 });
  paneMounts.set(el, {}); // another app rendered into the same pane meanwhile
  resolve({ render: (s) => drawn.push(s.n) });
  await tick();
  assert.deepStrictEqual(drawn, [], "the stale render must not paint");
});

test("only the latest of several pending renders paints", async () => {
  let resolve;
  const drawn = [];
  const render = lazyRender("t3", () => new Promise((r) => (resolve = r)));
  const el = new FakeEl("div");
  mount(render, el, { n: 1 });
  mount(render, el, { n: 2 });
  resolve({ render: (s) => drawn.push(s.n) });
  await tick();
  assert.deepStrictEqual(drawn, [2]);
});

test("a failed fetch shows a message and retries on the next open", async () => {
  let fail = true;
  const drawn = [];
  const render = lazyRender("t4", async () => {
    if (fail) throw new Error("offline");
    return { render: (s) => drawn.push(s.n) };
  });
  const el = new FakeEl("div");
  const err = console.error;
  console.error = () => {};
  try {
    mount(render, el, { n: 1 });
    await tick();
  } finally {
    console.error = err;
  }
  assert.match(el.childNodes[0].textContent, /couldn't load \(offline\)/);
  fail = false;
  mount(render, el, { n: 2 });
  await tick();
  assert.deepStrictEqual(drawn, [2]);
});
