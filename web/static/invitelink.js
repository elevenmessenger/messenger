// 🤖 invitelink.js: a new invite link, in a sheet: its QR code, the link, and a
// button that copies it. Split out of adminpanel.js, whose admin invites it
// was; Admin's People uses it for a link that's made again.
import { h } from "/static/dom.js";
import { verbs } from "/static/shellverbs.js";

export function showInviteLink(link, title, qrCanvas) {
  const backdrop = verbs.modal();
  let code = null;
  if (qrCanvas) {
    try {
      code = qrCanvas(link, { scale: 6, margin: 4 });
    } catch {
      code = "Link too long for QR";
    }
  }
  const box = h("div", { title: "Tap to select", style: "background:color-mix(in srgb,var(--ink) 5%,transparent);border-radius:8px;padding:12px;font-size:11px;font-family:monospace;word-break:break-all;color:var(--muted);margin:12px 0;cursor:pointer" }, link);
  box.onclick = () => {
    const range = document.createRange();
    range.selectNodeContents(box);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
  };
  const copy = h("button", { type: "button" }, "Copy");
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(link);
      copy.textContent = "Copied ✓";
      setTimeout(() => (copy.textContent = "Copy"), 2000);
    } catch {
      copy.textContent = "Select above to copy";
    }
  };
  const card = backdrop.querySelector(".sheet");
  card.setAttribute("aria-labelledby", "invitelink-title");
  card.append(h("h2", { id: "invitelink-title" }, title),
    code && h("div", { style: "text-align:center;margin:16px 0" }, code), box,
    h("div", { class: "row", style: "display:flex;gap:8px;margin-top:16px" }, copy, h("button", { type: "button", class: "secondary", onclick: () => backdrop.close() }, "Done")));
  copy.focus();
}
