// 🤖 Pure, framework-free helpers, kept DOM-light so they're unit-testable in
// Node (test/ui.test.mjs) — the format.js/ui.js convention carried over from
// Eleven.

// el builds DOM nodes without innerHTML — untrusted strings only ever land as
// textContent or attribute values.
export function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") node.className = v;
    else if (k === "dataset") Object.assign(node.dataset, v);
    else if (k.startsWith("on") && typeof v === "function") node.addEventListener(k.slice(2), v);
    else if (v !== undefined && v !== null) node.setAttribute(k, v);
  }
  for (const c of children.flat()) {
    if (c == null) continue;
    node.append(c.nodeType ? c : document.createTextNode(String(c)));
  }
  return node;
}

export function relTime(ms, nowMs = Date.now()) {
  const d = nowMs - ms;
  const min = 60_000, hour = 60 * min, day = 24 * hour;
  if (d < min) return "now";
  if (d < hour) return `${Math.floor(d / min)}m`;
  if (d < day) return `${Math.floor(d / hour)}h`;
  if (d < 7 * day) return `${Math.floor(d / day)}d`;
  const date = new Date(ms);
  return date.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

export function fullTime(ms) {
  return new Date(ms).toLocaleString(undefined, {
    weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit",
  });
}

export function initials(name, email) {
  const src = (name || "").trim() || (email || "").split("@")[0] || "?";
  const parts = src.split(/[\s._-]+/).filter(Boolean);
  if (parts.length >= 2) return (parts[0][0] + parts[1][0]).toUpperCase();
  return src.slice(0, 2).toUpperCase();
}

// Deterministic avatar hue from a string, so the same contact keeps a colour.
export function hueOf(s) {
  let h = 0;
  for (const ch of s || "") h = (h * 31 + ch.codePointAt(0)) % 360;
  return h;
}

// count + pluralised label ("1 message" / "2 messages"), locale-delimited.
export function countLabel(n, singular, plural = singular + "s") {
  return `${n.toLocaleString()} ${n === 1 ? singular : plural}`;
}

const STRIP_TAGS = new Set(["SCRIPT", "STYLE", "IFRAME", "OBJECT", "EMBED", "FORM", "LINK", "META", "BASE", "AUDIO", "VIDEO"]);

// sanitizeEmailHTML: DOMParser walk that drops active content, event handlers,
// javascript: URLs, and remote images (tracking pixels; Jelly blocks remote
// images by default too). Returns { html, blockedImages }.
export function sanitizeEmailHTML(dirty) {
  const doc = new DOMParser().parseFromString(dirty, "text/html");
  let blockedImages = 0;
  const walk = (node) => {
    for (const child of [...node.children]) {
      if (STRIP_TAGS.has(child.tagName)) {
        child.remove();
        continue;
      }
      for (const attr of [...child.attributes]) {
        const name = attr.name.toLowerCase();
        const value = attr.value.trim().toLowerCase();
        if (name.startsWith("on")) child.removeAttribute(attr.name);
        else if ((name === "href" || name === "src" || name === "xlink:href") && value.startsWith("javascript:")) {
          child.removeAttribute(attr.name);
        }
      }
      if (child.tagName === "IMG") {
        const src = child.getAttribute("src") || "";
        if (!src.startsWith("data:")) {
          blockedImages++;
          child.remove();
          continue;
        }
      }
      if (child.tagName === "A") {
        child.setAttribute("target", "_blank");
        child.setAttribute("rel", "noopener noreferrer");
      }
      walk(child);
    }
  };
  walk(doc.body);
  return { html: doc.body.innerHTML, blockedImages };
}

// Inbox partitions — Jelly's Inbox model verbatim: Brand new / Mine /
// Unassigned (ignored) / Assigned to someone else. Pure so it's Node-tested.
export function inboxSections(conversations, myId) {
  const sections = { brand_new: [], yours: [], unclaimed: [], not_yours: [] };
  for (const c of conversations) {
    const assigned = c.assignee_ids || [];
    if (assigned.includes(myId)) sections.yours.push(c);
    else if (assigned.length === 0 && !c.ignored_by_me) sections.brand_new.push(c);
    else if (assigned.length === 0) sections.unclaimed.push(c);
    else sections.not_yours.push(c);
  }
  return sections;
}

export const SECTION_TITLES = {
  brand_new: "Brand new",
  yours: "Mine",
  unclaimed: "Unassigned",
  not_yours: "Assigned to someone else",
};

export const LABEL_COLORS = [
  "gray", "cherry", "apricot", "pineapple", "gooseberry", "mint", "juniper",
  "blueberry", "huckleberry", "grape", "plum", "rhubarb", "strawberry",
];
