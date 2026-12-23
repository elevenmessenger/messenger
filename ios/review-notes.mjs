// 🤖 The pure half of asc-review-notes.mjs (test/review-notes.test.mjs).
import { parseJoinLinkFragment } from "../web/static/knock.js";

// maskLinks: enough to see which space a link is for, never the part that lets
// someone in. Release output ends up in transcripts, which are public.
export function maskLinks(text) {
  return (text || "").replace(/https?:\/\/[^\s)>\]]+/g, (u) => {
    try { return new URL(u).host + "/… (link hidden)"; } catch { return "(link hidden)"; }
  });
}

export function fillNotes(words, link) {
  if (words.split("{{LINK}}").length !== 2) throw new Error("the notes need exactly one {{LINK}}");
  return words.replace("{{LINK}}", () => link).trim() + "\n";
}

// checkReviewLink: a reviewer needs a reusable link that nobody has to approve.
// Reads the link's public state; joins nothing. Returns the space's host.
export async function checkReviewLink(link, get = fetch) {
  let u;
  try { u = new URL(link); } catch { throw new Error("that file doesn't hold a link"); }
  const id = u.pathname.replace(/\/$/, "") === "/ask" && (parseJoinLinkFragment(u.hash.slice(1)) || {}).L;
  if (u.protocol !== "https:" || !id) throw new Error("that isn't a reusable join link (an ordinary invite works only once)");
  const r = await get(`${u.origin}/api/join-link/${id}`);
  const s = r.ok ? await r.json() : {};
  if (!s.ok) throw new Error(`that join link isn't open${s.reason ? ": " + s.reason : ""}`);
  if (s.approval !== "auto") throw new Error("that join link asks an admin first; a reviewer would be left waiting");
  if (s.seats_full) throw new Error("that space is full, so the link asks an admin first");
  return u.host;
}
