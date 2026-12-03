// 🤖 dom.test.mjs — web/static/dom.js's h(), run against a minimal fake
// document (Node has no DOM), plus the web/home copies staying identical.
import { test } from "node:test";
import assert from "node:assert";
import { readFileSync } from "node:fs";

class FakeNode {
  constructor(tag) {
    this.nodeType = 1;
    this.tagName = tag;
    this.className = "";
    this.attrs = {};
    this.listeners = {};
    this.childNodes = [];
  }
  setAttribute(k, v) { this.attrs[k] = v; }
  addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); }
  append(...kids) {
    // Like the real append: strings become text nodes.
    for (const k of kids) this.childNodes.push(typeof k === "string" ? { text: k } : k);
  }
}
globalThis.document = { createElement: (tag) => new FakeNode(tag) };

const { h } = await import("../web/static/dom.js");

test("builds a tag with class, attributes and aria", () => {
  const n = h("button", { class: "primary", type: "button", "aria-label": "Close" });
  assert.strictEqual(n.tagName, "button");
  assert.strictEqual(n.className, "primary");
  assert.deepStrictEqual(n.attrs, { type: "button", "aria-label": "Close" });
});

test("on* functions become listeners; non-function on* values are dropped", () => {
  const fn = () => {};
  const n = h("button", { onclick: fn, onmouseover: "alert(1)" });
  assert.deepStrictEqual(n.listeners, { click: [fn] });
  assert.deepStrictEqual(n.attrs, {});
});

test("null/undefined/false attributes are skipped; true is an empty attribute", () => {
  const n = h("input", { disabled: false, hidden: true, title: null, name: undefined, tabindex: 0 });
  assert.deepStrictEqual(n.attrs, { hidden: "", tabindex: "0" });
});

test("string children are text, never parsed as HTML", () => {
  const n = h("p", {}, "<img src=x onerror=alert(1)>");
  assert.deepStrictEqual(n.childNodes, [{ text: "<img src=x onerror=alert(1)>" }]);
});

test("the attrs slot is never guessed: text there throws, objects as children stay text", () => {
  assert.throws(() => h("p", "hi"), TypeError);
  assert.throws(() => h("p", ["a"]), TypeError);
  // Decrypted content can be any JSON: a crafted object child is text, not attributes.
  const n = h("p", null, { onmouseover: "alert(1)", class: "x" });
  assert.deepStrictEqual(n.attrs, {});
  assert.strictEqual(n.className, "");
  assert.deepStrictEqual(n.childNodes, [{ text: "[object Object]" }]);
});

test("children flatten, numbers become text, falsy-empty children drop", () => {
  const n = h("ul", null, [[h("li", null, "one")], false && h("li", null, "never"), null, undefined, 2]);
  assert.strictEqual(n.childNodes.length, 2);
  assert.strictEqual(n.childNodes[0].tagName, "li");
  assert.deepStrictEqual(n.childNodes[1], { text: "2" });
});

test("0 and empty string are kept as children", () => {
  assert.deepStrictEqual(h("span", null, 0, "").childNodes, [{ text: "0" }, { text: "" }]);
});

test("home/web/static/dom.js is a byte-identical copy", () => {
  const web = readFileSync(new URL("../web/static/dom.js", import.meta.url), "utf8");
  const home = readFileSync(new URL("../home/web/static/dom.js", import.meta.url), "utf8");
  assert.strictEqual(home, web, "copy web/static/dom.js over home/web/static/dom.js");
});
