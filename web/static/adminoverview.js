// 🤖 adminoverview.js: Admin's Overview. What's waiting for an admin, and who
// has joined lately.
import { h } from "/static/dom.js";
import { nameList } from "/static/format.js";
import { head, repaint, row, rows } from "/static/adminrows.js";
import { NEEDS, CLEAR, LATELY, reportCount, askingCount, aboutWho, joinedLine } from "/static/adminwords.js";

const LATELY_DAYS = 30, LATELY_MOST = 5;

// needs: reports nobody has dealt with, and people asking to join. A phone
// shows this above the list of topics, so there can be two on the page.
export function needs({ open, asking }) {
  if (!open.length && !asking.length) return h("p", { class: "adminnote" }, CLEAR);
  const names = asking.map((q) => q.intro && q.intro.name).filter(Boolean);
  return [head(NEEDS), rows([
    open.length > 0 && row({ href: "#admin/reports", title: reportCount(open.length), sub: aboutWho(open.map((r) => ({ id: r.reported_id, name: r.reported_name }))) }),
    asking.length > 0 && row({ href: "#admin/invites/asking", title: askingCount(asking.length), sub: names.length === asking.length && names.length < 4 ? nameList(names) : null }),
  ])];
}

export function paintOverview(box, data, { bridge }) {
  const since = Date.now() / 1000 - LATELY_DAYS * 86400;
  const lately = data.here.filter((p) => !p.me && p.joined_at > since).sort((a, b) => b.joined_at - a.joined_at).slice(0, LATELY_MOST);
  repaint(box, needs(data), lately.length > 0 && [head(LATELY),
    rows(lately.map((p) => row({ href: "#admin/people/" + p.id, face: { name: p.name, photo: () => bridge.photoOf(p) }, title: p.name, sub: joinedLine(p) })))]);
}
