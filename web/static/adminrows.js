// 🤖 adminrows.js: the rows Admin's own pages are made of, and how a page is
// drawn again without losing your place in it.
import { avatarEl } from "/static/avatars.js";
import { h } from "/static/dom.js";
import { ICON_CHEVRON_LEFT } from "/static/icons.js";

export const styles = `
.adminrows { list-style: none; margin: 0 0 24px; padding: 0; background: var(--panel); border: 1px solid var(--border); border-radius: 14px; overflow: hidden; }
.adminrows li + li { border-top: 1px solid var(--border); }
.adminpage .adminrow { display: flex; align-items: center; gap: 12px; width: 100%; box-sizing: border-box; min-height: 52px; padding: 9px 16px; border-radius: 0; background: none; color: var(--ink); font-size: 15px; font-weight: 400; line-height: 1.3; text-align: left; text-decoration: none; white-space: normal; }
.adminpage :is(a, button).adminrow:hover { background: color-mix(in srgb, var(--ink) 5%, transparent); }
.adminpage .adminrow:focus-visible { outline-offset: -3px; }
.adminpage button.adminrow { font-weight: 600; }
.adminpage button.adminrow.danger { border: 0; color: var(--danger); }
.adminrow > .adminrow-text { flex: 1; min-width: 0; overflow-wrap: anywhere; }
.adminrow small { display: block; margin-top: 2px; font-size: 13px; font-weight: 400; color: var(--muted); }
.adminrow > .adminrow-end { flex: none; max-width: 45%; font-size: 14px; color: var(--muted); }
.adminrow > .adminrow-tag { flex: none; padding: 2px 10px; border-radius: 99px; background: var(--bubble-them); font-size: 13px; }
.adminrow > i { display: contents; }
.adminrow > i svg { flex: none; width: 18px; height: 18px; color: var(--muted); transform: rotate(180deg); }
.adminpage .adminpick { flex-wrap: wrap; }
.adminpick > .adminrow-text { flex: 1 1 130px; }
.adminpage .adminpick select { flex: none; width: auto; max-width: 100%; min-height: 40px; font-size: 15px; }
.adminpage .adminrow.adminswitch { cursor: pointer; }
.adminpage .adminswitch:has(:focus-visible) { outline: 2px solid var(--ink); outline-offset: -3px; }
.adminform > label { display: block; margin: 0 4px 6px; font-size: 15px; font-weight: 600; }
.adminpage .adminform > :is(input, textarea) { display: block; width: 100%; box-sizing: border-box; margin: 0 0 20px; font-size: 16px; }
.adminpage h2.adminhead { margin: 0 4px 8px; font-size: 15px; font-weight: 600; }
.adminpage .adminnote { margin: 0 4px 24px; font-size: 15px; line-height: 1.45; color: var(--muted); }
.adminask { padding: 16px; line-height: 1.45; }
.adminpage .adminask h2 { margin: 0 0 6px; font-size: 16px; }
.adminask p { margin: 0 0 14px; font-size: 15px; text-wrap: pretty; }
.adminask :is(h2, p):focus { outline: none; }
.adminask div { display: flex; flex-wrap: wrap; gap: 10px; }
`;

export const chevron = () => {
  const s = h("i", { "aria-hidden": "true", style: "display:contents" });
  s.innerHTML = ICON_CHEVRON_LEFT; // static, in-code
  return s;
};

// row is one line of a list: a link when it has somewhere to go, a button when
// it does something. key names it, so repaint can find it again.
export function row({ key, href, onclick, face, title, sub, end, tag, danger }) {
  const inside = [face && avatarFace(face), h("span", { class: "adminrow-text" }, title, sub && h("small", null, sub)), tag && h("span", { class: "adminrow-tag" }, tag), end && h("span", { class: "adminrow-end" }, end), href && chevron()];
  const attrs = { class: "adminrow" + (danger ? " danger" : ""), "data-key": key || href };
  return h("li", null, href ? h("a", { ...attrs, href }, inside) : onclick ? h("button", { ...attrs, type: "button", onclick }, inside) : h("div", attrs, inside));
}
// pick is a line with a list to choose from: [value, its words, can't be chosen].
export const pick = (key, title, sub, choices, now, onchange) => h("li", null, h("label", { class: "adminrow adminpick" },
  h("span", { class: "adminrow-text" }, title, sub && h("small", null, sub)),
  h("select", { "data-key": key, onchange }, choices.map(([v, words, off]) => h("option", { value: String(v), selected: v === now, disabled: !!off }, words)))));
// switchRow is a line that's a switch. input is the checkbox, made and kept by
// whoever asks.
export const switchRow = (input, title, sub) => h("li", null, h("label", { class: "adminrow adminswitch" },
  h("span", { class: "adminrow-text" }, title, sub && h("small", null, sub)), h("span", { class: "admin-switch" }, input, h("span", { class: "knob" }))));
export const rows = (items) => h("ul", { class: "adminrows" }, items);
export const head = (text) => h("h2", { class: "adminhead" }, text);

// A photo is fetched only when its row comes into view: a space can have
// hundreds of people.
const seen = new IntersectionObserver((entries) => {
  for (const e of entries) if (e.isIntersecting) { seen.unobserve(e.target); e.target.load(); }
});
export function avatarFace({ name, photo }, big) {
  let load;
  const inView = new Promise((done) => { load = done; });
  const el = avatarEl(name, () => inView.then(photo));
  if (big) el.classList.add("avatar-lg");
  el.setAttribute("aria-hidden", "true"); // the name is beside it
  el.load = load;
  seen.observe(el);
  return el;
}

// repaint replaces what's in a box, and puts the focus back on the same row. A
// box that would look the same is left alone: a sheet that's open may be about
// to give the focus back to something in it.
export function repaint(box, ...children) {
  const next = document.createElement("div");
  next.append(...children.flat(Infinity).filter(Boolean));
  if (next.innerHTML === box.innerHTML) return;
  const on = box.contains(document.activeElement) && document.activeElement.dataset.key;
  box.replaceChildren(...next.childNodes);
  if (on) box.querySelector(`[data-key="${CSS.escape(on)}"]`)?.focus({ preventScroll: true });
}
