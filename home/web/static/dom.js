// 🤖 dom.js — the one shared DOM-building helper.
//
//   h("button", { class: "primary", type: "button", "aria-label": "Close", onclick: close }, "×")
//   h("p", null, "Plain text child")
//   h("ul", null, items.map((t) => h("li", null, t)))
//
// The attrs slot is always there (null when empty). Unlike VanJS, a plain
// object is never guessed to be attributes: decrypted message content can be
// any JSON, and `h("p", payload.text)` must not let a crafted
// `{"onmouseover": "…"}` become attributes.
//
// Why our own and not a library: this is the ~25 lines of VanJS's tag
// function we actually want, without its reactive state (our state already
// comes from folding each thread's event log, and a second state model would
// mean two sources of truth). No build step, readable in one sitting.
//
// Why it's safe for untrusted content: string children become text nodes and
// attribute values go through setAttribute, so nothing here parses HTML.
// There is deliberately no `html`/`innerHTML` escape hatch (AGENTS.md: never
// innerHTML untrusted content); a caller that needs a static in-code SVG sets
// it on the returned node itself.
//
// Attribute rules:
//   - null / undefined / false: skipped, so `disabled: busy` just works.
//   - true: present as an empty attribute (`hidden: true`).
//   - class: the className.
//   - on<event> with a function: addEventListener(<event>, fn). A non-function
//     on<event> value is dropped, never written as an inline handler.
//   - anything else: setAttribute(name, String(value)), including aria-*.
// Attributes set the *initial* state; for live form state after build
// (`input.value`, `checkbox.checked`) assign the property on the node.
//
// Children: strings/numbers become text, nodes are appended, arrays are
// flattened, and null / undefined / false are dropped (so `cond && h(...)`
// works).
//
// home/web/static/dom.js is a byte-identical copy (each service embeds its
// own static dir); test/dom.test.mjs fails if the two drift.

export function h(tag, attrs, ...children) {
  const node = document.createElement(tag);
  if (attrs !== null && attrs !== undefined) {
    if (typeof attrs !== "object" || Array.isArray(attrs)) {
      throw new TypeError("dom.js h(): the second argument is attributes (or null); pass text as a child");
    }
    for (const [name, value] of Object.entries(attrs)) setAttr(node, name, value);
  }
  for (const child of children.flat(Infinity)) {
    if (child === null || child === undefined || child === false) continue;
    // Nodes append as-is; everything else becomes text (a stray object
    // renders as "[object Object]", never as markup or attributes).
    node.append(isNode(child) ? child : String(child));
  }
  return node;
}

function isNode(value) {
  return typeof value === "object" && value !== null && typeof value.nodeType === "number";
}

function setAttr(node, name, value) {
  if (value === null || value === undefined || value === false) return;
  if (name === "class") node.className = value;
  else if (name.startsWith("on")) { if (typeof value === "function") node.addEventListener(name.slice(2), value); }
  else if (value === true) node.setAttribute(name, "");
  else node.setAttribute(name, String(value));
}
