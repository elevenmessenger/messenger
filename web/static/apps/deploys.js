// The Deploys mini-app — the reference WEBHOOK CONSUMER (#610, docs/webhooks.md).
// The Webhooks app *creates* webhooks; this is the other half: an app that
// reacts to one. Point a webhook's namespace at "deploys" and its target at a
// group chat, add this app to that chat (⋮ → Apps), and every delivery your CI
// sends lands as an encrypted event this app folds — a quiet action line when a
// deploy succeeds, a loud message when one fails.
//
// Why it lives in a CHAT and not the space: an app only ever folds the log of
// the thread it lives in. The webhook must therefore point at the SAME chat this
// app is added to — a webhook aimed at the space thread will never reach a
// chat-placed app, and vice versa. That coupling is the whole lesson of this
// example; `places: ["chat"]` is what makes it honest.
//
// Copy this file to build your own consumer: change HOOK_NS, change readDelivery
// to understand your provider's payload, and change how you narrate it.
import { defineApp, namespace, addItem } from "../apps.js";

const N = namespace("deploys");

// The wire type belongs to the WEBHOOK, not to this app: the sidecar emits
// "webhooks.<ns>" (internal/hooks/hooks.go buildEvent), and a consumer claims
// the exact string. HOOK_NS must match the namespace an admin typed into
// /webhooks — change one and you must change the other, or nothing arrives.
const HOOK_NS = "deploys";
const HOOK_TYPE = "webhooks." + HOOK_NS;

// Keep the fold bounded: this is a live status board, not an archive. The full
// history stays in the thread log either way — this is just what we hold.
const KEEP = 20;

// An outside service's JSON is NOT a contract — it's whatever they send today.
// So every read is defensive: unknown shapes still record the delivery (you can
// see it arrived), they just don't get a verdict.
function readDelivery(e) {
  const req = e.req || {};
  let status = "";
  let project = "";
  // body_b64 marks a non-UTF-8 body carried base64url — never JSON.parse it.
  if (req.body && !req.body_b64) {
    try {
      const p = JSON.parse(req.body);
      status = String(p.status ?? p.conclusion ?? p.state ?? "");
      project = String(p.project ?? p.repository ?? p.name ?? "");
    } catch {} // not JSON, or not the shape we know — still a real delivery
  }
  return {
    ts: e.ts || 0,
    from: e.name || "",
    status,
    project,
    method: req.method || "?",
    path: req.path || "/",
  };
}

const OK_RE = /^(success|succeeded|passed|ok|completed|green)$/i;
const FAIL_RE = /^(fail|failed|failure|error|errored|red)$/i;
const verdict = (d) => (FAIL_RE.test(d.status) ? "fail" : OK_RE.test(d.status) ? "ok" : "unknown");
const subject = (d) => d.project || "a deploy";

export const app = defineApp({
  name: "deploys",
  title: "Deploys",
  blurb: "Watch deploys land in this chat",
  glyph: "🚀",
  // A group tool with no personal copy: a deploy board is only meaningful where
  // the team already talks, and the webhook has to aim at this exact thread.
  // Deliberately NOT "space" — see the header, and note that any listed app
  // declaring "space" switches /help's @everyone clause on (apps.js: `spacey`).
  places: ["chat"],

  initialState: () => ({ items: [] }),

  events: {
    // meta.id is the server message id, so the fold is idempotent by
    // construction: re-folding the window on reopen can't duplicate a row.
    [HOOK_TYPE]: (s, e, meta) => {
      const id = meta && meta.id != null ? String(meta.id) : `${e.ts || 0}-${e.uid || ""}`;
      return { items: addItem(s.items, { id, ...readDelivery(e) }).slice(-KEEP) };
    },
  },

  // Acting on the event, not just echoing it: a failure is worth interrupting
  // the conversation for (a real bot message), a success is not (a quiet
  // /me-style action line), and an unrecognised payload stays quiet but honest.
  // This hook — NOT chatMessage — is what keeps the app a takeover with a feed
  // voice, instead of growing a whole Chat view (apps/README.md § Companion).
  // Deliberately SILENT in the chat by default — no groupFeedMessage, no
  // preview, no unread. A webhook can be chatty (many deliveries), and this is a
  // status board, not a firehose in the conversation: it "acts" on each event by
  // updating its own Interface view (render below), which repaints live as
  // events fold. Nothing touches the group's feed, preview line, or unread dot.
  //
  // This matters at the FRAMEWORK level, not just as taste: the shell resolves
  // preview/unread/feed hooks by GLOBAL type ownership (apps.js appPreview /
  // appUnread / foldGroupAppEventBubble → typeOwner.get(type)), NOT by whether
  // this app was added to the thread. So a groupFeedMessage here would fire in
  // EVERY group any webhooks.deploys event reaches, even ones that never added
  // Deploys. Staying silent is the only way to keep "no output unless you opened
  // the board" true. An app that genuinely wants a feed line opts in knowingly.

  styles: `
.${N.cls("pane")} { padding: 12px 14px; }
.${N.cls("empty")} { color: var(--muted); font-size: 13px; line-height: 1.5; text-align: center; padding: 18px 0; }
.${N.cls("list")} { list-style: none; margin: 0; padding: 0; }
.${N.cls("item")} { display: flex; align-items: baseline; gap: 8px; padding: 7px 2px; border-bottom: 1px solid var(--border); }
.${N.cls("item")}:last-child { border-bottom: none; }
/* State is never colour alone (CLAUDE.md): the glyph and the label carry it too. */
.${N.cls("mark")} { flex: 0 0 auto; font-size: 13px; }
.${N.cls("what")} { flex: 1 1 auto; min-width: 0; font-size: 14px; overflow-wrap: anywhere; }
.${N.cls("fail")} .${N.cls("what")} { color: var(--danger, #c62828); font-weight: 600; }
.${N.cls("when")} { flex: 0 0 auto; font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums; }
`,

  // Rebuilt from state on every change (not `incremental`) — the simplest
  // correct thing, and it's what makes a shared group instance converge.
  render(state, el, ctx) {
    const items = (state && state.items) || [];
    const pane = document.createElement("div");
    pane.className = ctx.cls("pane");

    if (!items.length) {
      const empty = document.createElement("p");
      empty.className = ctx.cls("empty");
      // Name the exact coupling, because "nothing here" is nearly always this.
      empty.textContent = `Nothing yet. In Webhooks, create one with the namespace “${HOOK_NS}” pointed at this chat — deliveries will show up here.`;
      pane.appendChild(empty);
      el.appendChild(pane);
      return;
    }

    const list = document.createElement("ul");
    list.className = ctx.cls("list");
    // Newest first; the fold appends, so walk it backwards.
    for (const d of [...items].reverse()) {
      const v = verdict(d);
      const li = document.createElement("li");
      li.className = ctx.cls("item") + (v === "fail" ? " " + ctx.cls("fail") : "");

      const mark = document.createElement("span");
      mark.className = ctx.cls("mark");
      mark.textContent = v === "fail" ? "🚨" : v === "ok" ? "✅" : "•";

      const what = document.createElement("span");
      what.className = ctx.cls("what");
      // Payload text is an outside service's — textContent, never innerHTML.
      what.textContent =
        v === "fail"
          ? `${subject(d)} failed`
          : v === "ok"
            ? `${subject(d)} deployed`
            : `${d.method} ${d.path}${d.status ? ` — ${d.status}` : ""}`;

      const when = document.createElement("time");
      when.className = ctx.cls("when");
      if (d.ts) {
        when.dateTime = new Date(d.ts).toISOString();
        when.textContent = new Date(d.ts).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
      }

      li.append(mark, what, when);
      list.appendChild(li);
    }
    pane.appendChild(list);
    el.appendChild(pane);
  },
});
